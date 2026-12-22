/*
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included
 * in all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
 * OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
 * PAWEL W. OLSZTA BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
 * IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
 * CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */

/*
 * Frame presentation through Core Animation.
 *
 * -[NSOpenGLContext flushBuffer] swaps a pair of surfaces owned by the driver.
 * It has no usable vsync (the swap interval is ignored), and it blocks for as
 * long as the window server holds on to a surface, so an occasional frame takes
 * tens of milliseconds. Instead, copy the finished back buffer into an
 * IOSurface and make that the contents of a layer covering the view:
 *
 *   back buffer --blit--> IOSurface --layer.contents--> window server
 *
 * The application still renders to the real default framebuffer, so depth,
 * stencil, accumulation, aux and multisample buffers all behave as before.
 *
 * Nothing here waits for the display; see fg_display_cocoa.m for the pacing.
 */

#define FREEGLUT_BUILDING_LIB
#include <GL/freeglut.h>
#include "../fg_internal.h"

#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <OpenGL/CGLIOSurface.h>
#import <QuartzCore/QuartzCore.h>
#include <OpenGL/glext.h>

#include "fg_present_cocoa.h"

/* One on screen, one queued in the window server and one being drawn, plus a
 * spare for when the window server is late. Allocated as they are needed. */
#define FG_PRESENT_BUFFERS 4

/* First of the texture names used in compatibility contexts; see
 * fghCreateBuffer. */
#define FG_PRESENT_TEXTURE_NAME 0x7F5A0001

/* How a color buffer is described to IOSurface and to OpenGL */
typedef struct {
    OSType surfaceFormat;
    int    bytesPerPixel;
    GLenum internalFormat, format, type;
} FGSurfaceFormat;

static const FGSurfaceFormat fghFormatRGBA8 = {
    kCVPixelFormatType_32BGRA, 4, GL_RGBA8, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV
};
static const FGSurfaceFormat fghFormatRGB10A2 = {
    kCVPixelFormatType_ARGB2101010LEPacked, 4, GL_RGB10_A2, GL_BGRA, GL_UNSIGNED_INT_2_10_10_10_REV
};
static const FGSurfaceFormat fghFormatRGBA16F = {
    kCVPixelFormatType_64RGBAHalf, 8, GL_RGBA16F_ARB, GL_RGBA, GL_HALF_FLOAT_ARB
};

typedef struct {
    IOSurfaceRef surface;
    GLuint       texture;
    GLuint       framebuffer;
    GLsync       rendered; /* signaled once the GPU has finished the copy */
    uint64_t     frame;    /* frame last shown in this buffer */
} FGPresentBuffer;

typedef struct {
    GLboolean              supported;
    GLboolean              coreProfile;
    const FGSurfaceFormat *format;
    CALayer               *layer;
    FGPresentBuffer        buffers[FG_PRESENT_BUFFERS];
    int                    bufferCount;
    int                    width, height;
    uint64_t               frame;
} FGPresenter;

static void fghDestroyBuffers( FGPresenter *presenter )
{
    int i;

    for ( i = 0; i < presenter->bufferCount; i++ ) {
        FGPresentBuffer *buffer = &presenter->buffers[i];

        glDeleteSync( buffer->rendered );
        glDeleteFramebuffers( 1, &buffer->framebuffer );
        glDeleteTextures( 1, &buffer->texture );
        CFRelease( buffer->surface );
    }
    memset( presenter->buffers, 0, sizeof( presenter->buffers ) );
    presenter->bufferCount = 0;
}

/* Leaves the new framebuffer bound for drawing. */
static FGPresentBuffer *fghCreateBuffer( FGPresenter *presenter, NSOpenGLContext *context )
{
    FGPresentBuffer       *buffer = &presenter->buffers[presenter->bufferCount];
    const FGSurfaceFormat *format = presenter->format;
    CGLError               error;
    GLenum                 status;
    GLint                  boundTexture;

    NSDictionary *properties = @{
        (id)kIOSurfaceWidth : @( presenter->width ),
        (id)kIOSurfaceHeight : @( presenter->height ),
        (id)kIOSurfaceBytesPerElement : @( format->bytesPerPixel ),
        (id)kIOSurfacePixelFormat : @( format->surfaceFormat ),
    };
    buffer->surface = IOSurfaceCreate( (CFDictionaryRef)properties );
    if ( !buffer->surface )
        return NULL;

    /* Compatibility contexts let applications pick texture names themselves,
     * and many old programs simply use 1, 2, 3... Taking one of those would
     * make their glBindTexture( GL_TEXTURE_2D ) fail, so stay out of the way.
     * Core contexts only accept generated names. */
    if ( presenter->coreProfile )
        glGenTextures( 1, &buffer->texture );
    else
        buffer->texture = FG_PRESENT_TEXTURE_NAME + presenter->bufferCount;

    glGetIntegerv( GL_TEXTURE_BINDING_RECTANGLE_ARB, &boundTexture );
    glBindTexture( GL_TEXTURE_RECTANGLE_ARB, buffer->texture );
    error = CGLTexImageIOSurface2D( [context CGLContextObj],
        GL_TEXTURE_RECTANGLE_ARB,
        format->internalFormat,
        presenter->width,
        presenter->height,
        format->format,
        format->type,
        buffer->surface,
        0 );
    glBindTexture( GL_TEXTURE_RECTANGLE_ARB, boundTexture );

    glGenFramebuffers( 1, &buffer->framebuffer );
    glBindFramebuffer( GL_DRAW_FRAMEBUFFER, buffer->framebuffer );
    glFramebufferTexture2D(
        GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE_ARB, buffer->texture, 0 );
    status = glCheckFramebufferStatus( GL_DRAW_FRAMEBUFFER );

    presenter->bufferCount++; /* fghDestroyBuffers now owns it, even on failure */

    if ( error != kCGLNoError || status != GL_FRAMEBUFFER_COMPLETE ) {
        fgWarning( "Cannot render to an IOSurface (CGL error %d, framebuffer status 0x%x)", error, status );
        return NULL;
    }
    return buffer;
}

/*
 * Pick a buffer the window server is not reading and bind it for drawing.
 * Returns NULL if no buffer could be created.
 */
static FGPresentBuffer *fghAcquireBuffer( FGPresenter *presenter, NSOpenGLContext *context )
{
    FGPresentBuffer *oldest = NULL;
    FGPresentBuffer *idle   = NULL;
    int              i;

    for ( i = 0; i < presenter->bufferCount; i++ ) {
        FGPresentBuffer *buffer = &presenter->buffers[i];

        if ( buffer->frame == presenter->frame )
            continue; /* the current contents of the layer */
        if ( !oldest || buffer->frame < oldest->frame )
            oldest = buffer;
        if ( !IOSurfaceIsInUse( buffer->surface ) && ( !idle || buffer->frame < idle->frame ) )
            idle = buffer;
    }

    if ( !idle && presenter->bufferCount < FG_PRESENT_BUFFERS )
        return fghCreateBuffer( presenter, context );

    /* With every buffer in use the application is outrunning the display, which
     * takes glutSwapInterval( 0 ). Tearing is what that asks for. */
    if ( !idle )
        idle = oldest;

    /* Do not let the CPU queue up frames faster than the GPU can draw them. */
    glClientWaitSync( idle->rendered, GL_SYNC_FLUSH_COMMANDS_BIT, NSEC_PER_SEC );
    glDeleteSync( idle->rendered );
    idle->rendered = NULL;

    glBindFramebuffer( GL_DRAW_FRAMEBUFFER, idle->framebuffer );
    return idle;
}

/* Copy the back buffer to an IOSurface, leaving the application's GL state as
 * it was. Returns NULL if the copy is not possible. */
static IOSurfaceRef fghCopyBackBuffer( FGPresenter *presenter, NSOpenGLContext *context )
{
    FGPresentBuffer *buffer;
    GLint            drawFramebuffer, readFramebuffer, readBuffer;
    GLboolean        scissor = glIsEnabled( GL_SCISSOR_TEST );

    glGetIntegerv( GL_DRAW_FRAMEBUFFER_BINDING, &drawFramebuffer );
    glGetIntegerv( GL_READ_FRAMEBUFFER_BINDING, &readFramebuffer );

    buffer = fghAcquireBuffer( presenter, context );
    if ( buffer ) {
        glBindFramebuffer( GL_READ_FRAMEBUFFER, 0 );
        glGetIntegerv( GL_READ_BUFFER, &readBuffer );
        glReadBuffer( GL_BACK );
        glDisable( GL_SCISSOR_TEST );

        glBlitFramebuffer( 0,
            0,
            presenter->width,
            presenter->height,
            0,
            0,
            presenter->width,
            presenter->height,
            GL_COLOR_BUFFER_BIT,
            GL_NEAREST );

        glReadBuffer( readBuffer );
        if ( scissor )
            glEnable( GL_SCISSOR_TEST );

        buffer->frame    = ++presenter->frame;
        buffer->rendered = glFenceSync( GL_SYNC_GPU_COMMANDS_COMPLETE, 0 );
    }

    glBindFramebuffer( GL_DRAW_FRAMEBUFFER, drawFramebuffer );
    glBindFramebuffer( GL_READ_FRAMEBUFFER, readFramebuffer );

    /* The window server waits for submitted GPU work, but only once it has been
     * submitted. */
    glFlush( );

    return buffer ? buffer->surface : NULL;
}

/* Hand a finished frame to the window server. */
static void fghShowSurface( FGPresenter *presenter, NSView *view, IOSurfaceRef surface )
{
    CALayer *layer  = presenter->layer;
    CGRect   bounds = NSRectToCGRect( [view bounds] );

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    if ( [layer superlayer] != [view layer] )
        [[view layer] insertSublayer:layer atIndex:0];
    if ( !CGRectEqualToRect( [layer frame], bounds ) )
        [layer setFrame:bounds];
    [layer setContents:(id)surface];

    [CATransaction commit];

    /* An earlier layer change in this event loop turn, such as a new window
     * title, leaves an implicit transaction open. The commit above then only
     * joins it, and the frame would wait for the next turn. Commit it now. */
    [CATransaction flush];
}

static FGPresenter *fghCreatePresenter( SFG_Window *window )
{
    FGPresenter         *presenter   = calloc( 1, sizeof( FGPresenter ) );
    NSOpenGLPixelFormat *pixelFormat = window->Window.pContext.PixelFormat;
    GLint                profile = 0, stereo = 0, colorBits = 0, alphaBits = 0;

    if ( !presenter )
        fgError( "Out of memory in %s", __func__ );

    [pixelFormat getValues:&profile forAttribute:NSOpenGLPFAOpenGLProfile forVirtualScreen:0];
    [pixelFormat getValues:&stereo forAttribute:NSOpenGLPFAStereo forVirtualScreen:0];
    [pixelFormat getValues:&colorBits forAttribute:NSOpenGLPFAColorSize forVirtualScreen:0];
    [pixelFormat getValues:&alphaBits forAttribute:NSOpenGLPFAAlphaSize forVirtualScreen:0];

    /* Match the precision of the color buffer. A multisample resolve would not
     * accept a different format either. */
    if ( colorBits > 32 )
        presenter->format = &fghFormatRGBA16F;
    else if ( alphaBits == 2 )
        presenter->format = &fghFormatRGB10A2;
    else
        presenter->format = &fghFormatRGBA8;

    presenter->coreProfile = profile != 0 && profile != NSOpenGLProfileVersionLegacy;
    presenter->supported   = !stereo && !getenv( "FREEGLUT_NO_LAYER_PRESENT" );

    if ( presenter->supported && !presenter->coreProfile ) {
        const char *extensions = (const char *)glGetString( GL_EXTENSIONS );

        presenter->supported = extensions && strstr( extensions, "GL_ARB_framebuffer_object" ) &&
                               strstr( extensions, "GL_ARB_sync" );
    }

    /* GL's first row is the bottom one and Core Animation's is the top one, so
     * flip the layer. zPosition keeps it below the layers of subwindows. */
    presenter->layer = [[CALayer alloc] init];
    [presenter->layer setOpaque:YES];

    /* Framebuffer alpha must not make the window translucent, but Core Animation
     * blends it even in an opaque layer. The contents count as premultiplied, so
     * over black they come out as exactly the framebuffer's RGB. */
    [presenter->layer setBackgroundColor:CGColorGetConstantColor( kCGColorBlack )];

    [presenter->layer setAffineTransform:CGAffineTransformMakeScale( 1, -1 )];
    [presenter->layer setAutoresizingMask:kCALayerWidthSizable | kCALayerHeightSizable];
    [presenter->layer setZPosition:-1];

    /* Framebuffers are not high-DPI (see fgPlatformOpenWindow), so Retina
     * displays scale them up. Keep the pixels sharp, as flushBuffer does. */
    [presenter->layer setMagnificationFilter:kCAFilterNearest];

    return presenter;
}

GLboolean fgCocoaPresentFrame( SFG_Window *window )
{
    AUTORELEASE_POOL;

    NSOpenGLContext *context  = (NSOpenGLContext *)window->Window.Context;
    NSOpenGLContext *previous = [NSOpenGLContext currentContext];
    NSView          *view     = (NSView *)window->Window.pContext.View;
    int              width    = window->State.pWState.FrameBufferWidth;
    int              height   = window->State.pWState.FrameBufferHeight;
    IOSurfaceRef     surface;
    FGPresenter     *presenter;

    if ( ![view layer] || width <= 0 || height <= 0 )
        return GL_FALSE;

    if ( previous != context )
        [context makeCurrentContext];

    if ( !window->Window.pContext.Presenter )
        window->Window.pContext.Presenter = fghCreatePresenter( window );
    presenter = window->Window.pContext.Presenter;

    if ( presenter->supported ) {
        if ( width != presenter->width || height != presenter->height ) {
            fghDestroyBuffers( presenter );
            presenter->width  = width;
            presenter->height = height;
        }

        surface = fghCopyBackBuffer( presenter, context );
        if ( surface ) {
            fghShowSurface( presenter, view, surface );
        }
        else {
            /* Do not leave a stale frame covering what flushBuffer shows. */
            fghDestroyBuffers( presenter );
            [presenter->layer removeFromSuperlayer];
            presenter->supported = GL_FALSE;
        }
    }

    if ( previous != context )
        [previous makeCurrentContext];

    return presenter->supported;
}

void fgCocoaDestroyPresenter( SFG_Window *window )
{
    AUTORELEASE_POOL;

    FGPresenter     *presenter = window->Window.pContext.Presenter;
    NSOpenGLContext *previous  = [NSOpenGLContext currentContext];

    if ( !presenter )
        return;

    [(NSOpenGLContext *)window->Window.Context makeCurrentContext];
    fghDestroyBuffers( presenter );
    if ( previous )
        [previous makeCurrentContext];
    else
        [NSOpenGLContext clearCurrentContext];

    [presenter->layer removeFromSuperlayer];
    [presenter->layer release];
    free( presenter );
    window->Window.pContext.Presenter = NULL;
}
