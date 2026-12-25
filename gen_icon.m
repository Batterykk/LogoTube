/*
 * gen_icon.m — Generates a sharp macOS squircle AppIcon.iconset PNG set
 * showing a glowing vintage fluorescent tube on dark anodized space-black background.
 */
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>

static void renderIcon(int px, NSString *outPath) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:px
                      pixelsHigh:px
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    rep.size = NSMakeSize(px, px);

    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *gc = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSGraphicsContext setCurrentContext:gc];
    CGContextRef ctx = [gc CGContext];

    CGFloat s = (CGFloat)px;
    CGFloat pad = s * 0.095;
    NSRect card = NSMakeRect(pad, pad, s - pad * 2.0, s - pad * 2.0);
    CGFloat rad = card.size.width * 0.225;

    NSBezierPath *squircle = [NSBezierPath bezierPathWithRoundedRect:card xRadius:rad yRadius:rad];

    /* Drop shadow for macOS icon depth */
    CGContextSaveGState(ctx);
    NSShadow *sh = [[NSShadow alloc] init];
    sh.shadowOffset = NSMakeSize(0, -s * 0.015);
    sh.shadowBlurRadius = s * 0.035;
    sh.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.45];
    [sh set];
    [[NSColor colorWithRed:0.08 green:0.095 blue:0.12 alpha:1.0] setFill];
    [squircle fill];
    CGContextRestoreGState(ctx);

    /* Clip inside squircle */
    CGContextSaveGState(ctx);
    [squircle addClip];

    /* Subtle dark slate vertical gradient */
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat bgComps[] = {
        0.13, 0.15, 0.19, 1.0,
        0.05, 0.06, 0.08, 1.0
    };
    CGFloat bgLocs[] = {0.0, 1.0};
    CGGradientRef bgGrad = CGGradientCreateWithColorComponents(cs, bgComps, bgLocs, 2);
    CGContextDrawLinearGradient(ctx, bgGrad, CGPointMake(0, NSMaxY(card)), CGPointMake(0, NSMinY(card)), 0);
    CGGradientRelease(bgGrad);

    /* Ambient cool cyan-white glow behind the diagonal fluorescent tube */
    CGFloat glowComps[] = {
        0.78, 0.96, 1.0, 0.52,
        0.30, 0.72, 0.96, 0.16,
        0.05, 0.06, 0.08, 0.0
    };
    CGFloat glowLocs[] = {0.0, 0.45, 1.0};
    CGGradientRef glowGrad = CGGradientCreateWithColorComponents(cs, glowComps, glowLocs, 3);
    CGPoint center = CGPointMake(s * 0.5, s * 0.52);
    CGContextDrawRadialGradient(ctx, glowGrad, center, s * 0.02, center, s * 0.44, 0);
    CGGradientRelease(glowGrad);
    CGColorSpaceRelease(cs);

    /* Rotate slightly for dynamic iconic look */
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, s * 0.5, s * 0.51);
    CGContextRotateCTM(ctx, 0.42); /* ~24 deg tilt */

    CGFloat tubeW = s * 0.56;
    CGFloat tubeH = s * 0.105;
    NSRect tube = NSMakeRect(-tubeW * 0.5, -tubeH * 0.5, tubeW, tubeH);

    /* Aluminum end caps */
    CGFloat capW = s * 0.062;
    NSRect leftCap  = NSMakeRect(NSMinX(tube) - capW + s * 0.01, -tubeH * 0.58, capW, tubeH * 1.16);
    NSRect rightCap = NSMakeRect(NSMaxX(tube) - s * 0.01, -tubeH * 0.58, capW, tubeH * 1.16);
    [[NSColor colorWithRed:0.56 green:0.60 blue:0.66 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:leftCap xRadius:s * 0.018 yRadius:s * 0.018] fill];
    [[NSBezierPath bezierPathWithRoundedRect:rightCap xRadius:s * 0.018 yRadius:s * 0.018] fill];

    /* Brass contact pins sticking out */
    CGFloat pinW = s * 0.028;
    CGFloat pinH = s * 0.016;
    [[NSColor colorWithRed:0.86 green:0.74 blue:0.44 alpha:1.0] setFill];
    NSRectFill(NSMakeRect(NSMinX(leftCap) - pinW, -tubeH * 0.28, pinW, pinH));
    NSRectFill(NSMakeRect(NSMinX(leftCap) - pinW,  tubeH * 0.12, pinW, pinH));
    NSRectFill(NSMakeRect(NSMaxX(rightCap),       -tubeH * 0.28, pinW, pinH));
    NSRectFill(NSMakeRect(NSMaxX(rightCap),        tubeH * 0.12, pinW, pinH));

    /* Glowing tube bloom */
    CGContextSaveGState(ctx);
    NSShadow *tubeGlow = [[NSShadow alloc] init];
    tubeGlow.shadowOffset = NSMakeSize(0, 0);
    tubeGlow.shadowBlurRadius = s * 0.085;
    tubeGlow.shadowColor = [NSColor colorWithRed:0.72 green:0.95 blue:1.0 alpha:0.95];
    [tubeGlow set];
    NSBezierPath *tp = [NSBezierPath bezierPathWithRoundedRect:tube xRadius:tubeH * 0.45 yRadius:tubeH * 0.45];
    [[NSColor colorWithRed:0.92 green:0.985 blue:1.0 alpha:1.0] setFill];
    [tp fill];
    CGContextRestoreGState(ctx);

    /* Subtle dark aged cathode burn rings + warm amber flicker hint on left end */
    CGContextSaveGState(ctx);
    [tp addClip];
    [[NSColor colorWithRed:1.0 green:0.62 blue:0.24 alpha:0.38] setFill];
    NSRectFillUsingOperation(NSMakeRect(NSMinX(tube), NSMinY(tube), s * 0.055, tubeH), NSCompositingOperationSourceOver);
    /* Hot pure-white inner plasma core */
    NSRect core = NSInsetRect(tube, s * 0.02, tubeH * 0.26);
    [[NSColor whiteColor] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:core xRadius:core.size.height * 0.5 yRadius:core.size.height * 0.5] fill];
    CGContextRestoreGState(ctx);

    CGContextRestoreGState(ctx);

    /* Small sharp electric spark bolt near lower-right */
    NSBezierPath *bolt = [NSBezierPath bezierPath];
    CGFloat bx = s * 0.67, by = s * 0.26, bs = s * 0.14;
    [bolt moveToPoint:NSMakePoint(bx + bs * 0.15, by + bs * 0.95)];
    [bolt lineToPoint:NSMakePoint(bx - bs * 0.25, by + bs * 0.35)];
    [bolt lineToPoint:NSMakePoint(bx + bs * 0.08, by + bs * 0.35)];
    [bolt lineToPoint:NSMakePoint(bx - bs * 0.18, by - bs * 0.25)];
    [bolt lineToPoint:NSMakePoint(bx + bs * 0.42, by + bs * 0.48)];
    [bolt lineToPoint:NSMakePoint(bx + bs * 0.08, by + bs * 0.48)];
    [bolt closePath];
    [[NSColor colorWithRed:1.0 green:0.86 blue:0.32 alpha:0.95] setFill];
    [bolt fill];

    /* Crisp top inner rim highlight */
    [[NSColor colorWithWhite:1.0 alpha:0.16] setStroke];
    [squircle setLineWidth:fmax(1.0, s * 0.004)];
    [squircle stroke];

    CGContextRestoreGState(ctx);
    [NSGraphicsContext restoreGraphicsState];

    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [png writeToFile:outPath atomically:YES];
}

int main(int argc, const char *argv[]) {
    if (argc < 2) return 1;
    @autoreleasepool {
        NSString *dir = [NSString stringWithUTF8String:argv[1]];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        struct { int px; const char *name; } specs[] = {
            {16,   "icon_16x16.png"},
            {32,   "icon_16x16@2x.png"},
            {32,   "icon_32x32.png"},
            {64,   "icon_32x32@2x.png"},
            {128,  "icon_128x128.png"},
            {256,  "icon_128x128@2x.png"},
            {256,  "icon_256x256.png"},
            {512,  "icon_256x256@2x.png"},
            {512,  "icon_512x512.png"},
            {1024, "icon_512x512@2x.png"},
        };
        for (size_t i = 0; i < sizeof(specs)/sizeof(specs[0]); i++) {
            NSString *p = [dir stringByAppendingPathComponent:[NSString stringWithUTF8String:specs[i].name]];
            renderIcon(specs[i].px, p);
        }
    }
    return 0;
}
