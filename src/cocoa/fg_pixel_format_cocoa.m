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

#define FREEGLUT_BUILDING_LIB
#include <GL/freeglut.h>
#include "../fg_internal.h"

#import <Cocoa/Cocoa.h>

#include "fg_pixel_format_cocoa.h"

enum {
    FG_COCOA_MAX_PIXEL_FORMAT_ATTRS = 128,
    FG_COCOA_MAX_CANDIDATES         = 12,   /* request values per dimension  */
    FG_COCOA_MAX_RESULTS            = 64,   /* distinct formats kept         */
    FG_COCOA_MAX_REQUESTS           = 2048  /* maximum requests per search   */
};

static GLboolean fghCocoaUsesUnsupportedPixelMode( void )
{
    if ( fgState.DisplayMode & GLUT_INDEX )
        return GL_TRUE;

    if ( fgState.DisplayMode & GLUT_LUMINANCE )
        return GL_TRUE;

    /* GLUT_SRGB is always satisfiable on macOS: the framebuffer is
     * sRGB-capable and the app opts in with glEnable(GL_FRAMEBUFFER_SRGB). */

    return GL_FALSE;
}

/* -- PIXEL FORMAT SEARCH SPACE -------------------------------------------- */

/* NSOpenGLPixelFormat returns one format per request. Search candidate
 * requests, then filter and rank the returned formats with the shared
 * criteria logic. fghDimensions defines the search order. */

typedef enum {
    FG_COCOA_DIM_COLOR,    /* NSOpenGLPFAColorSize,  per RGB channel */
    FG_COCOA_DIM_ALPHA,    /* NSOpenGLPFAAlphaSize                   */
    FG_COCOA_DIM_ACCUM,    /* NSOpenGLPFAAccumSize,  per channel     */
    FG_COCOA_DIM_DEPTH,    /* NSOpenGLPFADepthSize                   */
    FG_COCOA_DIM_STENCIL,  /* NSOpenGLPFAStencilSize                 */
    FG_COCOA_DIM_AUX,      /* NSOpenGLPFAAuxBuffers                  */
    FG_COCOA_DIM_SAMPLES,  /* NSOpenGLPFASamples                     */
    FG_COCOA_DIM_COUNT
} FGCocoaDimension;

static const FGCapability fghColorCaps[]   = { FG_CAP_RED, FG_CAP_GREEN, FG_CAP_BLUE };
static const FGCapability fghAlphaCaps[]   = { FG_CAP_ALPHA };
static const FGCapability fghAccumCaps[]   = { FG_CAP_ACCUM_RED, FG_CAP_ACCUM_GREEN,
                                               FG_CAP_ACCUM_BLUE, FG_CAP_ACCUM_ALPHA };
static const FGCapability fghDepthCaps[]   = { FG_CAP_DEPTH };
static const FGCapability fghStencilCaps[] = { FG_CAP_STENCIL };
static const FGCapability fghAuxCaps[]     = { FG_CAP_AUX };
static const FGCapability fghSamplesCaps[] = { FG_CAP_SAMPLES };

/* Ascending search seeds, supplemented by values from the display string.
 * Returned formats are validated; sizes omitted from the search may be missed. */
static const int fghColorSeeds[]   = { 5, 8, 10, 16 };
static const int fghAlphaSeeds[]   = { 0, 2, 8, 16 };  /* 2: only way to reach RGB10_A2 */
static const int fghAccumSeeds[]   = { 0, 8, 16, 32 };
static const int fghDepthSeeds[]   = { 0, 16, 24, 32 };
static const int fghStencilSeeds[] = { 0, 1, 8 };
static const int fghAuxSeeds[]     = { 0, 1, 2, 3, 4 };
static const int fghSamplesSeeds[] = { 0, 2, 4, 8, 16 };

typedef struct {
    const FGCapability *caps;       /* capabilities this request value drives */
    int                 capCount;
    const int          *seeds;
    int                 seedCount;
    int                 maxValue;
    GLboolean           climb;      /* stop at the first passing request */
} FGCocoaDimensionInfo;

/* Search combinations of depth, stencil, accumulation, aux and sample counts.
 * Within each combination, try color and alpha sizes in ascending order and
 * stop at the first passing format to prefer the smallest suitable request.
 * COLOR and ALPHA must remain first: their loops run inside the other
 * dimensions' combination loop. */
static const FGCocoaDimensionInfo fghDimensions[FG_COCOA_DIM_COUNT] = {
    { fghColorCaps,   3, fghColorSeeds,   4, 16, GL_TRUE  },
    { fghAlphaCaps,   1, fghAlphaSeeds,   4, 16, GL_TRUE  },
    { fghAccumCaps,   4, fghAccumSeeds,   4, 32, GL_FALSE },
    { fghDepthCaps,   1, fghDepthSeeds,   4, 32, GL_FALSE },
    { fghStencilCaps, 1, fghStencilSeeds, 3,  8, GL_FALSE },
    { fghAuxCaps,     1, fghAuxSeeds,     5,  4, GL_FALSE },
    { fghSamplesCaps, 1, fghSamplesSeeds, 5, 16, GL_FALSE }
};

/* First dimension included in the combination loop. */
#define FG_COCOA_DIM_FIRST_FANOUT FG_COCOA_DIM_ACCUM

static void fghAddCandidate( int *values, int *count, int value, int maxValue )
{
    int i;

    if ( value < 0 || value > maxValue || *count >= FG_COCOA_MAX_CANDIDATES )
        return;

    for ( i = 0; i < *count; i++ )
        if ( values[i] == value )
            return;

    values[( *count )++] = value;
}

static GLboolean fghDimensionOwnsCapability( const FGCocoaDimensionInfo *info,
                                             FGCapability capability )
{
    int i;

    for ( i = 0; i < info->capCount; i++ )
        if ( info->caps[i] == capability )
            return GL_TRUE;

    return GL_FALSE;
}

/* Write ascending request candidates to out[] and return their count.
 * Color and alpha retain all candidates. Other dimensions retain only the
 * smallest unless a criterion prefers larger values, limiting the search.
 * Zero means no candidate satisfies this dimension's criteria. */
static int fghBuildDimensionCandidates( const FGDisplayStringCriteria *c,
                                        FGCocoaDimension dimension, int *out )
{
    const FGCocoaDimensionInfo *info = &fghDimensions[dimension];
    int pool[FG_COCOA_MAX_CANDIDATES];
    int poolCount   = 0;
    int prefersMore = 0;
    int count       = 0;
    int i, j;

    for ( i = 0; i < info->seedCount; i++ )
        fghAddCandidate( pool, &poolCount, info->seeds[i], info->maxValue );

    for ( i = 0; i < c->count; i++ ) {
        const FGCriterion *crit = &c->entries[i].criterion;

        if ( !fghDimensionOwnsCapability( info, c->entries[i].capability ) )
            continue;

        if ( fghCriterionPreference( crit->comparison ) > 0 )
            prefersMore = 1;

        /* Include explicit bounds and adjacent values for strict comparisons. */
        fghAddCandidate( pool, &poolCount, crit->value, info->maxValue );
        if ( crit->comparison == FG_GT )
            fghAddCandidate( pool, &poolCount, crit->value + 1, info->maxValue );
        if ( crit->comparison == FG_LT )
            fghAddCandidate( pool, &poolCount, crit->value - 1, info->maxValue );
    }

    /* Sort ascending to visit the smallest allowed request first. */
    for ( i = 1; i < poolCount; i++ ) {
        int key = pool[i];

        for ( j = i - 1; j >= 0 && pool[j] > key; j-- )
            pool[j + 1] = pool[j];
        pool[j + 1] = key;
    }

    for ( i = 0; i < poolCount; i++ ) {
        GLboolean allowed = GL_TRUE;

        for ( j = 0; j < c->count && allowed; j++ )
            if ( fghDimensionOwnsCapability( info, c->entries[j].capability ) &&
                 !fghCriterionPasses( c->entries[j].criterion, pool[i] ) )
                allowed = GL_FALSE;

        if ( !allowed )
            continue;

        out[count++] = pool[i];
        if ( !info->climb && !prefersMore )
            break;
    }

    return count;
}

/* -- ATTRIBUTE LISTS ------------------------------------------------------ */

static int fghBuildAttrsFromRequest( NSOpenGLPixelFormatAttribute *attrs, const int *request )
{
    int n = 0;
    int colorBits   = request[FG_COCOA_DIM_COLOR] * 3;
    int alphaBits   = request[FG_COCOA_DIM_ALPHA];
    int accumBits   = request[FG_COCOA_DIM_ACCUM] * 4;
    int depthBits   = request[FG_COCOA_DIM_DEPTH];
    int stencilBits = request[FG_COCOA_DIM_STENCIL];
    int auxBuffers  = request[FG_COCOA_DIM_AUX];
    int samples     = request[FG_COCOA_DIM_SAMPLES];

    attrs[n++] = NSOpenGLPFAAccelerated;
    /* Request color precision close to the supplied size. */
    attrs[n++] = NSOpenGLPFAClosestPolicy;

    if ( colorBits > 0 ) {
        attrs[n++] = NSOpenGLPFAColorSize;
        attrs[n++] = colorBits;
    }
    if ( alphaBits > 0 ) {
        attrs[n++] = NSOpenGLPFAAlphaSize;
        attrs[n++] = alphaBits;
    }
    if ( accumBits > 0 ) {
        attrs[n++] = NSOpenGLPFAAccumSize;
        attrs[n++] = accumBits;
    }
    if ( depthBits > 0 ) {
        attrs[n++] = NSOpenGLPFADepthSize;
        attrs[n++] = depthBits;
    }
    if ( stencilBits > 0 ) {
        attrs[n++] = NSOpenGLPFAStencilSize;
        attrs[n++] = stencilBits;
    }
    if ( auxBuffers > 0 ) {
        attrs[n++] = NSOpenGLPFAAuxBuffers;
        attrs[n++] = auxBuffers;
    }
    if ( samples > 0 ) {
        attrs[n++] = NSOpenGLPFAMultisample;
        attrs[n++] = NSOpenGLPFASampleBuffers;
        attrs[n++] = 1;
        attrs[n++] = NSOpenGLPFASamples;
        attrs[n++] = samples;
    }

    return n;
}

static int fghBuildAttrsFromDisplayMode( NSOpenGLPixelFormatAttribute *attrs )
{
    int n = 0;

    attrs[n++] = NSOpenGLPFAAccelerated;
    attrs[n++] = NSOpenGLPFAColorSize;
    attrs[n++] = 24;
    attrs[n++] = NSOpenGLPFAAlphaSize;
    attrs[n++] = 8;

    if ( fgState.DisplayMode & GLUT_DEPTH ) {
        attrs[n++] = NSOpenGLPFADepthSize;
        attrs[n++] = 24;
    }
    if ( fgState.DisplayMode & GLUT_STENCIL ) {
        attrs[n++] = NSOpenGLPFAStencilSize;
        attrs[n++] = 8;
    }
    if ( fgState.DisplayMode & GLUT_ACCUM ) {
        attrs[n++] = NSOpenGLPFAAccumSize;
        attrs[n++] = 32;
    }
    if ( fgState.DisplayMode & GLUT_AUX ) {
        attrs[n++] = NSOpenGLPFAAuxBuffers;
        attrs[n++] = fghNumberOfAuxBuffersRequested( );
    }
    if ( fgState.DisplayMode & GLUT_MULTISAMPLE ) {
        attrs[n++] = NSOpenGLPFAMultisample;
        attrs[n++] = NSOpenGLPFASampleBuffers;
        attrs[n++] = 1;
        attrs[n++] = NSOpenGLPFASamples;
        attrs[n++] = fgState.SampleNumber;
    }

    return n;
}

/* NULL uses DisplayMode; otherwise use the candidate request. */
static void fghBuildPixelFormatAttrs( NSOpenGLPixelFormatAttribute *attrs, GLboolean isMenu,
                                      const int *request )
{
    int attrIndex = request ? fghBuildAttrsFromRequest( attrs, request )
                            : fghBuildAttrsFromDisplayMode( attrs );

    if ( fgState.DisplayMode & GLUT_DOUBLE )
        attrs[attrIndex++] = NSOpenGLPFADoubleBuffer;
    if ( fgState.DisplayMode & GLUT_STEREO )
        attrs[attrIndex++] = NSOpenGLPFAStereo;

    attrs[attrIndex++] = NSOpenGLPFAOpenGLProfile;
    if ( fgState.MajorVersion == 3 && !isMenu )
        attrs[attrIndex++] = NSOpenGLProfileVersion3_2Core;
    else if ( fgState.MajorVersion == 4 && !isMenu )
        attrs[attrIndex++] = NSOpenGLProfileVersion4_1Core;
    else
        attrs[attrIndex++] = NSOpenGLProfileVersionLegacy;

    attrs[attrIndex++] = 0;
}

static int fghGetPixelFormatValue( NSOpenGLPixelFormat *pixelFormat, NSOpenGLPixelFormatAttribute attribute )
{
    GLint value = 0;

    [pixelFormat getValues:&value forAttribute:attribute forVirtualScreen:0];
    return value;
}

/* Read format capabilities for shared filtering and ranking. */
static void fghReadPixelFormatValues( NSOpenGLPixelFormat *pixelFormat, int *values )
{
    int colorSize    = fghGetPixelFormatValue( pixelFormat, NSOpenGLPFAColorSize );
    int alphaSize    = fghGetPixelFormatValue( pixelFormat, NSOpenGLPFAAlphaSize );
    int accumSize    = fghGetPixelFormatValue( pixelFormat, NSOpenGLPFAAccumSize );
    int depthSize    = fghGetPixelFormatValue( pixelFormat, NSOpenGLPFADepthSize );
    int stencilSize  = fghGetPixelFormatValue( pixelFormat, NSOpenGLPFAStencilSize );
    int auxBuffers   = fghGetPixelFormatValue( pixelFormat, NSOpenGLPFAAuxBuffers );
    int samples      = fghGetPixelFormatValue( pixelFormat, NSOpenGLPFASamples );
    int rgbColorSize = colorSize - alphaSize;

    /* NSOpenGLPFAColorSize sometimes includes alpha; recover the per-channel
     * RGB size as best we can for the shared comparison. */
    if ( rgbColorSize < 0 )
        rgbColorSize = colorSize;

    values[FG_CAP_RED]         = rgbColorSize / 3;
    values[FG_CAP_GREEN]       = rgbColorSize / 3;
    values[FG_CAP_BLUE]        = rgbColorSize / 3;
    values[FG_CAP_ALPHA]       = alphaSize;
    values[FG_CAP_DEPTH]       = depthSize;
    values[FG_CAP_STENCIL]     = stencilSize;
    values[FG_CAP_ACCUM_RED]   = accumSize / 4;
    values[FG_CAP_ACCUM_GREEN] = accumSize / 4;
    values[FG_CAP_ACCUM_BLUE]  = accumSize / 4;
    values[FG_CAP_ACCUM_ALPHA] = accumSize / 4;
    values[FG_CAP_SAMPLES]     = samples;
    values[FG_CAP_AUX]         = auxBuffers;
    /* Use normalized RGB bits so the total includes alpha exactly once. */
    values[FG_CAP_BUFFER]      = rgbColorSize + alphaSize;
    /* Only hardware-accelerated formats are requested (NSOpenGLPFAAccelerated),
     * so no format ever carries a slow caveat; "slow=1" is unsatisfiable. */
    values[FG_CAP_SLOW]        = 0;
}

static GLboolean fghPixelFormatMatchesRequestedFlags( NSOpenGLPixelFormat *pixelFormat )
{
    if ( fgState.DisplayMode & GLUT_DOUBLE ) {
        if ( !fghGetPixelFormatValue( pixelFormat, NSOpenGLPFADoubleBuffer ) )
            return GL_FALSE;
    }

    if ( fgState.DisplayMode & GLUT_STEREO ) {
        if ( !fghGetPixelFormatValue( pixelFormat, NSOpenGLPFAStereo ) )
            return GL_FALSE;
    }

    return GL_TRUE;
}

GLboolean fgCocoaIsValidContextRequest( int majorVersion, int minorVersion, int contextFlags, int contextProfile )
{
    (void)contextFlags;

    if ( majorVersion < 2 || ( majorVersion == 2 && minorVersion <= 1 ) ) {
        if ( contextProfile != 0 && contextProfile != GLUT_COMPATIBILITY_PROFILE )
            return GL_FALSE;
        return GL_TRUE;
    }

    if ( ( majorVersion == 3 && minorVersion >= 2 ) || ( majorVersion == 4 && minorVersion <= 1 ) )
        return contextProfile == GLUT_CORE_PROFILE;

    if ( majorVersion == 3 && minorVersion < 2 )
        return GL_FALSE;

    if ( majorVersion > 4 || ( majorVersion == 4 && minorVersion > 1 ) )
        return GL_FALSE;

    return GL_FALSE;
}


/* -- SELECTION ------------------------------------------------------------ */

static NSOpenGLPixelFormat *fghCreatePixelFormatForRequest( GLboolean isMenu, const int *request )
{
    NSOpenGLPixelFormatAttribute attrs[FG_COCOA_MAX_PIXEL_FORMAT_ATTRS];

    fghBuildPixelFormatAttrs( attrs, isMenu, request );
    return [[NSOpenGLPixelFormat alloc] initWithAttributes:attrs];
}

/* Record a matching format. Once the result limit is reached, keep only the
 * best-ranked formats. Return GL_TRUE for any match, recorded or not. */
static GLboolean fghRecordCandidateFormat( NSOpenGLPixelFormat *pixelFormat, const int *request,
                                           int requests[][FG_COCOA_DIM_COUNT],
                                           int values[][FG_CAP_COUNT], int *found )
{
    const FGDisplayStringCriteria *c = &fgState.DisplayStrCriteria;
    int       candidateValues[FG_CAP_COUNT];
    GLboolean passed;
    int       i;

    fghReadPixelFormatValues( pixelFormat, candidateValues );
    passed = ( fghCriteriaPass( c, candidateValues ) &&
               fghPixelFormatMatchesRequestedFlags( pixelFormat ) ) ? GL_TRUE : GL_FALSE;
    if ( !passed )
        return GL_FALSE;

    /* Deduplicate formats by the capabilities used for ranking. */
    for ( i = 0; i < *found; i++ )
        if ( memcmp( values[i], candidateValues, sizeof candidateValues ) == 0 )
            return GL_TRUE;

    if ( *found == FG_COCOA_MAX_RESULTS ) {
        /* The search ascends, so the formats preferred by >, >=, < and <= come
         * last. Drop the lowest-ranked entry to make room for a better one. */
        int worst = 0;

        for ( i = 1; i < *found; i++ )
            if ( fghCriteriaCompare( c, values[i], values[worst] ) >= 0 )
                worst = i;

        if ( fghCriteriaCompare( c, candidateValues, values[worst] ) >= 0 )
            return GL_TRUE;

        /* Close the gap to retain search order for ties. */
        ( *found )--;
        memmove( &values[worst], &values[worst + 1],
                 (size_t)( *found - worst ) * sizeof( values[0] ) );
        memmove( &requests[worst], &requests[worst + 1],
                 (size_t)( *found - worst ) * sizeof( requests[0] ) );
    }

    memcpy( values[*found], candidateValues, sizeof candidateValues );
    memcpy( requests[*found], request, (size_t)FG_COCOA_DIM_COUNT * sizeof( int ) );
    ( *found )++;
    return GL_TRUE;
}

/* Collect distinct matching formats and their requests, up to the search
 * limits. Try color and alpha in ascending order for each combination of
 * the other dimensions. Return the number of recorded formats. */
static int fghCollectCandidateFormats( GLboolean isMenu,
                                       int requests[][FG_COCOA_DIM_COUNT],
                                       int values[][FG_CAP_COUNT] )
{
    const FGDisplayStringCriteria *c = &fgState.DisplayStrCriteria;
    int candidates[FG_COCOA_DIM_COUNT][FG_COCOA_MAX_CANDIDATES];
    int candidateCount[FG_COCOA_DIM_COUNT];
    int index[FG_COCOA_DIM_COUNT];
    int request[FG_COCOA_DIM_COUNT];
    int found = 0;
    int tried = 0;
    int d;

    for ( d = 0; d < FG_COCOA_DIM_COUNT; d++ ) {
        candidateCount[d] =
            fghBuildDimensionCandidates( c, (FGCocoaDimension)d, candidates[d] );
        /* Every dimension needs at least one candidate. */
        if ( candidateCount[d] == 0 )
            return 0;
        index[d] = 0;
    }

    for ( ; ; ) {
        GLboolean done = GL_FALSE;
        int ci, ai;

        for ( d = FG_COCOA_DIM_FIRST_FANOUT; d < FG_COCOA_DIM_COUNT; d++ )
            request[d] = candidates[d][index[d]];

        for ( ci = 0; ci < candidateCount[FG_COCOA_DIM_COLOR] && !done; ci++ ) {
            for ( ai = 0; ai < candidateCount[FG_COCOA_DIM_ALPHA] && !done; ai++ ) {
                NSOpenGLPixelFormat *pixelFormat;

                request[FG_COCOA_DIM_COLOR] = candidates[FG_COCOA_DIM_COLOR][ci];
                request[FG_COCOA_DIM_ALPHA] = candidates[FG_COCOA_DIM_ALPHA][ai];

                if ( ++tried > FG_COCOA_MAX_REQUESTS )
                    return found;

                pixelFormat = fghCreatePixelFormatForRequest( isMenu, request );
                if ( !pixelFormat ) {
                    /* If even the smallest color and alpha request fails, this
                     * combination is unsupported; larger requests would only
                     * use up the request limit. */
                    if ( ci == 0 && ai == 0 )
                        done = GL_TRUE;
                    continue;
                }

                done = fghRecordCandidateFormat( pixelFormat, request, requests, values, &found );
                [pixelFormat release];
            }
        }

        /* Advance to the next combination of request values. */
        for ( d = FG_COCOA_DIM_COUNT - 1; d >= FG_COCOA_DIM_FIRST_FANOUT; d-- ) {
            if ( ++index[d] < candidateCount[d] )
                break;
            index[d] = 0;
        }
        if ( d < FG_COCOA_DIM_FIRST_FANOUT )
            break;
    }

    return found;
}

static NSOpenGLPixelFormat *fghSelectPixelFormatByCriteria( GLboolean isMenu )
{
    const FGDisplayStringCriteria *c = &fgState.DisplayStrCriteria;
    int requests[FG_COCOA_MAX_RESULTS][FG_COCOA_DIM_COUNT];
    int values[FG_COCOA_MAX_RESULTS][FG_CAP_COUNT];
    int order[FG_COCOA_MAX_RESULTS];
    int count, chosen, i, j;

    count = fghCollectCandidateFormats( isMenu, requests, values );
    if ( count == 0 )
        return nil;

    for ( i = 0; i < count; i++ )
        order[i] = i;

    /* Rank by left-to-right criterion precedence, retaining search order
     * for ties. */
    for ( i = 1; i < count; i++ ) {
        int key = order[i];

        for ( j = i - 1;
              j >= 0 && fghCriteriaCompare( c, values[order[j]], values[key] ) > 0;
              j-- )
            order[j + 1] = order[j];
        order[j + 1] = key;
    }

    /* num is a 1-based index into the distinct formats found by this search.
     * Out-of-range indices have no match. */
    if ( c->haveNum )
        chosen = ( c->num >= 1 && c->num <= count ) ? order[c->num - 1] : -1;
    else
        chosen = order[0];

    if ( chosen < 0 )
        return nil;

    return fghCreatePixelFormatForRequest( isMenu, requests[chosen] );
}

NSOpenGLPixelFormat *fgCocoaCreatePixelFormat( GLboolean isMenu )
{
    NSOpenGLPixelFormat *pixelFormat;

    if ( fghCocoaUsesUnsupportedPixelMode( ) )
        return nil;

    if ( !fgCocoaIsValidContextRequest(
             fgState.MajorVersion, fgState.MinorVersion, fgState.ContextFlags, fgState.ContextProfile ) ) {
        return nil;
    }

    if ( fgState.DisplayStrCriteria.haveDisplayString )
        return fghSelectPixelFormatByCriteria( isMenu );

    pixelFormat = fghCreatePixelFormatForRequest( isMenu, NULL );
    if ( pixelFormat && !fghPixelFormatMatchesRequestedFlags( pixelFormat ) ) {
        [pixelFormat release];
        pixelFormat = nil;
    }

    return pixelFormat;
}

GLboolean fgCocoaIsDisplayModePossible( GLboolean isMenu )
{
    NSOpenGLPixelFormat *pixelFormat = fgCocoaCreatePixelFormat( isMenu );

    if ( !pixelFormat )
        return GL_FALSE;

    [pixelFormat release];
    return GL_TRUE;
}
