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

#include <GL/freeglut.h>
#include "../fg_internal.h"

#include <pthread.h>

#import <Cocoa/Cocoa.h>
#import <CoreVideo/CVDisplayLink.h>

#include "fg_present_cocoa.h"

/*
 * Frame pacing.
 *
 * Presenting a frame (fg_present_cocoa.m) returns at once, so the rate has to
 * come from the display itself. Each display with a window on it has a clock: a
 * display link that counts refreshes. After presenting, glutSwapBuffers waits
 * until the count has advanced by the window's swap interval since its previous
 * swap:
 *
 *   refresh n            refresh n+1          refresh n+2
 *   | draw present wait  | draw present wait  | ...
 *
 * so each frame is drawn straight after a refresh, with a whole interval to
 * spare, and is on its way as soon as it is finished. Counting per window lets
 * windows that redraw together share a refresh instead of taking one each.
 *
 * A frame that is not finished in time has already used up its wait. With a
 * positive interval (vsync, the default) it waits for the next refresh anyway:
 *
 *   refresh n            refresh n+1          refresh n+2
 *   | draw ............. | .... present wait  | ...
 *
 * so the rate drops to an even fraction of the display's, and the next frame
 * cannot replace this one before it has been shown. With a negative interval
 * (adaptive vsync) the next frame starts at once: a higher rate, but uneven.
 */

typedef struct tagFGDisplayClock {
    CGDirectDisplayID         display;
    CVDisplayLinkRef          link; /* NULL if the display has none */
    uint64_t                  refreshes;   /* guarded by clockMutex */
    uint64_t                  refreshTime; /* of the last one; guarded by clockMutex */
    uint64_t                  period;      /* guarded by clockMutex */
    uint64_t                  lastSwap;    /* refresh in which any window last swapped */
    uint64_t                  startTime;   /* when the link was last started */
    struct tagFGDisplayClock *next;
} FGDisplayClock;

/* A display link goes quiet if its display is unplugged or put to sleep. After
 * this many missed refreshes, pace frames by the system clock instead. */
#define FG_CLOCK_GRACE 4

/* How often to try to bring a quiet link back */
#define FG_CLOCK_RESTART_INTERVAL NSEC_PER_SEC

static pthread_mutex_t clockMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  clockCond  = PTHREAD_COND_INITIALIZER;

static uint64_t fghNow( void )
{
    return clock_gettime_nsec_np( CLOCK_UPTIME_RAW );
}

/* Runs on the display link's own thread, once per refresh. */
static CVReturn fghDisplayLinkCallback( CVDisplayLinkRef link,
    const CVTimeStamp                                   *now,
    const CVTimeStamp                                   *outputTime,
    CVOptionFlags                                        flagsIn,
    CVOptionFlags                                       *flagsOut,
    void                                                *context )
{
    FGDisplayClock *clock = context;

    pthread_mutex_lock( &clockMutex );
    clock->refreshes++;
    clock->refreshTime = fghNow( );
    if ( outputTime->videoTimeScale > 0 && outputTime->videoRefreshPeriod > 0 )
        clock->period = outputTime->videoRefreshPeriod * NSEC_PER_SEC / outputTime->videoTimeScale;
    pthread_cond_broadcast( &clockCond );
    pthread_mutex_unlock( &clockMutex );

    return kCVReturnSuccess;
}

static void fghStopClock( FGDisplayClock *clock )
{
    if ( clock->link ) {
        CVDisplayLinkStop( clock->link ); /* the callback does not run again */
        CVDisplayLinkRelease( clock->link );
        clock->link = NULL;
    }
}

/* CVDisplayLinkCreateWithActiveCGDisplays is not an option: it ignores which
 * display the window is on, and on some macOS versions it always fails. */
static void fghStartClock( FGDisplayClock *clock )
{
    CVReturn error;

    clock->startTime = fghNow( );

    error = CVDisplayLinkCreateWithCGDisplay( clock->display, &clock->link );
    if ( error == kCVReturnSuccess )
        error = CVDisplayLinkSetOutputCallback( clock->link, fghDisplayLinkCallback, clock );
    if ( error == kCVReturnSuccess )
        error = CVDisplayLinkStart( clock->link );

    if ( error != kCVReturnSuccess ) {
        DBG( "No display link for display %u (CVReturn %d)", clock->display, error );
        fghStopClock( clock );
    }
}

/* Find or create the clock of the display showing most of the window. */
static FGDisplayClock *fghClockForWindow( SFG_PlatformDisplay *pDisplay, SFG_Window *window )
{
    NSScreen         *screen  = [(NSWindow *)window->Window.Handle screen];
    CGDirectDisplayID display = [[screen deviceDescription][@"NSScreenNumber"] unsignedIntValue];
    CGDisplayModeRef  mode;
    double            rate;
    FGDisplayClock   *clock;

    if ( !screen ) /* off screen */
        display = CGMainDisplayID( );

    for ( clock = pDisplay->Clocks; clock; clock = clock->next )
        if ( clock->display == display )
            return clock;

    clock = calloc( 1, sizeof( FGDisplayClock ) );
    if ( !clock )
        fgError( "Out of memory in %s", __func__ );

    /* Used until the link reports the real period. The rate is 0 if unknown. */
    mode = CGDisplayCopyDisplayMode( display ); /* NULL if just unplugged */
    rate = mode ? CGDisplayModeGetRefreshRate( mode ) : 0;
    CGDisplayModeRelease( mode );

    clock->display     = display;
    clock->period      = (uint64_t)( NSEC_PER_SEC / ( rate > 0 ? rate : 60.0 ) );
    clock->refreshTime = fghNow( );
    clock->next        = pDisplay->Clocks;
    pDisplay->Clocks   = clock;
    fghStartClock( clock );

    return clock;
}

void fgCocoaReleaseDisplayClocks( void )
{
    FGDisplayClock *clock = fgDisplay.pDisplay.Clocks;

    while ( clock ) {
        FGDisplayClock *next = clock->next;

        fghStopClock( clock );
        free( clock );
        clock = next;
    }
    fgDisplay.pDisplay.Clocks = NULL;
}

/* Wait until the window's next frame is due. */
static void fghWaitForRefresh( FGDisplayClock *clock, SFG_PlatformContext *pContext )
{
    uint64_t interval = abs( pContext->SwapInterval );
    uint64_t due, now, quiet, grace, period;

    pthread_mutex_lock( &clockMutex );

    /* Refreshes on different displays are not comparable, so start afresh when
     * the window has moved to another one. */
    if ( pContext->Clock != clock ) {
        pContext->Clock       = clock;
        pContext->LastRefresh = clock->refreshes;
    }

    due = pContext->LastRefresh + interval;

    /* Late if a refresh has passed since the last swap of any window. If not, a
     * frame that is already due merely shares the refresh another window waited
     * for. */
    if ( pContext->SwapInterval > 0 && clock->refreshes != clock->lastSwap )
        due = MAX( due, clock->refreshes + 1 );

    period = clock->period;
    grace  = period * FG_CLOCK_GRACE;
    now    = fghNow( );
    quiet  = now - clock->refreshTime;

    while ( clock->refreshes < due && quiet < grace ) {
        struct timespec timeout = { 0, (long)( grace - quiet ) };

        pthread_cond_timedwait_relative_np( &clockCond, &clockMutex, &timeout );
        now   = fghNow( );
        quiet = now - clock->refreshTime;
    }

    pContext->LastRefresh = clock->refreshes;
    clock->lastSwap       = clock->refreshes;
    pthread_mutex_unlock( &clockMutex );

    if ( pContext->LastRefresh >= due ) {
        pContext->LastSwap = now;
    }
    else { /* the link has gone quiet */
        uint64_t wake = pContext->LastSwap + period * interval;

        if ( now - clock->startTime > FG_CLOCK_RESTART_INTERVAL ) {
            fghStopClock( clock );
            fghStartClock( clock );
        }
        if ( wake > now )
            usleep( (useconds_t)( ( wake - now ) / NSEC_PER_USEC ) );

        /* Not the time now: usleep oversleeps, and that must not add up. */
        pContext->LastSwap = MAX( wake, now );
    }
}

void fgPlatformGlutSwapBuffers( SFG_PlatformDisplay *pDisplayPtr, SFG_Window *CurrentWindow )
{
    AUTORELEASE_POOL;

    SFG_PlatformContext *pContext = &CurrentWindow->Window.pContext;

    if ( !fgCocoaPresentFrame( CurrentWindow ) )
        [(NSOpenGLContext *)CurrentWindow->Window.Context flushBuffer];

    if ( pContext->SwapInterval != 0 )
        fghWaitForRefresh( fghClockForWindow( pDisplayPtr, CurrentWindow ), pContext );
}

void fgPlatformInitSwapCtl( void )
{
    /* Nothing to look up: swap control does not depend on GL extensions. */
}

/*
 * As with GLX_EXT_swap_control, the interval belongs to the current window and
 * starts out as 1. Negative intervals select adaptive vsync.
 */
void fgPlatformSwapInterval( int n )
{
    if ( fgStructure.CurrentWindow )
        fgStructure.CurrentWindow->Window.pContext.SwapInterval = n;
}

int fgPlatformExtSupported( const char *ext )
{
    /* Unlike GLX and WGL, macOS has no window system extensions to list. */
    return 0;
}
