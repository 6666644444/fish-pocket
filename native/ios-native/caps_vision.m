// vision: read what is in an image — text, barcodes, what it is a picture of,
// how many faces. All on device, no network, no permission.
//
// **Why this needs no permission and still has a boundary.** Vision analyses an
// image the caller already has; it reaches no camera and no photo library. But
// it takes a *path*, and a path is the one argument that can point somewhere
// the caller was never meant to reach. So every path goes through
// `dsh_root_real` — the engine's own filesystem view — which confines this to
// exactly the files a plugin could already open with `fs`. It widens nothing;
// it only saves the caller from shipping the bytes to a model.
//
// Faces are counted and boxed, never identified: there is no recognition here
// and none is planned. "How many people are in this photo" is a different
// question from "who", and only the first one is answered.
#import "dsh_ios_native.h"
#import "root.h"
#import <Vision/Vision.h>
#import <ImageIO/ImageIO.h>
#import <PDFKit/PDFKit.h>
#import <UIKit/UIKit.h>
#include <math.h>
#include <stdint.h>

static const NSUInteger kMaxItems = 200;
/// Vision names over a thousand things in any photo. This bounds the reply; it
/// is not a view about which of them matter.
static const NSUInteger kMaxLabels = 25;

/// Vision is CPU-bound and can take seconds on a large image. Node's thread must
/// not wait on it and the main thread must not either.
static dispatch_queue_t vision_queue(void) {
  static dispatch_queue_t queue;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    queue = dispatch_queue_create("com.wsw.dsh-ios.vision",
                                  dispatch_queue_attr_make_with_qos_class(
                                    DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
  });
  return queue;
}

/// Load the image an engine path names, or nil with a reason the agent can read.
///
/// `orientation` comes back alongside it, and it is not optional detail: a
/// CGImage carries pixels and nothing else, so a photo shot sideways and stored
/// with an EXIF rotation loads as a sideways image. Handing that to Vision makes
/// the text in it unreadable — which is exactly the common case here, a receipt
/// photographed in portrait. Vision takes the orientation as an argument rather
/// than wanting the pixels rotated, so this is a value to carry, not a transform
/// to apply.
static CGImageRef copy_image(NSString *path, CGImagePropertyOrientation *orientation,
                             NSString **error) CF_RETURNS_RETAINED {
  if (![path isKindOfClass:NSString.class] || path.length == 0) {
    *error = @"this operation needs a 'path' to an image file";
    return NULL;
  }
  char real[4096];
  if (dsh_root_real(path.fileSystemRepresentation, real, sizeof(real)) != 0) {
    *error = [NSString stringWithFormat:@"'%@' is not a path this app can reach", path];
    return NULL;
  }
  NSURL *url = [NSURL fileURLWithPath:@(real)];
  CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
  if (source == NULL) {
    *error = [NSString stringWithFormat:@"'%@' could not be opened as an image", path];
    return NULL;
  }
  CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
  // Absent for a screenshot or a file that was never rotated; 1 ("up") is the
  // right answer then, and also the right answer for a value we cannot read.
  *orientation = kCGImagePropertyOrientationUp;
  NSDictionary *properties =
    (__bridge_transfer NSDictionary *)CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
  NSNumber *stored = properties[(__bridge NSString *)kCGImagePropertyOrientation];
  if ([stored isKindOfClass:NSNumber.class] && stored.unsignedIntValue >= 1 && stored.unsignedIntValue <= 8) {
    *orientation = (CGImagePropertyOrientation)stored.unsignedIntValue;
  }
  CFRelease(source);
  if (image == NULL) {
    *error = [NSString stringWithFormat:@"'%@' is not an image this device can read", path];
    return NULL;
  }
  return image;
}

/// Run `requests` over the image at `path` and hand the results to `next`.
static void with_vision(NSString *path, DshNativeReply reply,
                        NSArray<VNRequest *> *requests, void (^next)(void)) {
  NSString *error = nil;
  CGImagePropertyOrientation orientation = kCGImagePropertyOrientationUp;
  CGImageRef image = copy_image(path, &orientation, &error);
  if (image == NULL) { reply(nil, error); return; }

  dispatch_async(vision_queue(), ^{
    VNImageRequestHandler *handler =
      [[VNImageRequestHandler alloc] initWithCGImage:image orientation:orientation options:@{}];
    NSError *runError = nil;
    BOOL ok = [handler performRequests:requests error:&runError];
    CGImageRelease(image);
    if (!ok) {
      reply(nil, runError.localizedDescription ?: @"the image could not be analysed");
      return;
    }
    next();
  });
}

/// A normalised Vision box as the pixel-free rectangle callers can reason about.
static NSDictionary *box_json(CGRect box) {
  return @{@"x": @(box.origin.x), @"y": @(box.origin.y),
           @"width": @(box.size.width), @"height": @(box.size.height)};
}

static void recognize_text(NSDictionary *args, DshNativeReply reply) {
  VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
  request.recognitionLevel = [args[@"level"] isEqualToString:@"fast"]
                             ? VNRequestTextRecognitionLevelFast
                             : VNRequestTextRecognitionLevelAccurate;
  // Without this the default is English only, and a Chinese receipt comes back
  // as a handful of mangled Latin letters rather than as an obvious failure.
  NSArray *languages = args[@"languages"];
  request.recognitionLanguages = [languages isKindOfClass:NSArray.class] && languages.count > 0
                                 ? languages : @[@"zh-Hans", @"zh-Hant", @"en-US"];
  request.usesLanguageCorrection = YES;

  with_vision(args[@"path"], reply, @[request], ^{
    NSMutableArray *lines = [NSMutableArray array];
    NSMutableArray *text = [NSMutableArray array];
    for (VNRecognizedTextObservation *observation in request.results) {
      if (lines.count >= kMaxItems) break;
      VNRecognizedText *best = [observation topCandidates:1].firstObject;
      if (best.string.length == 0) continue;
      [text addObject:best.string];
      [lines addObject:@{@"text": best.string,
                         @"confidence": @(best.confidence),
                         @"box": box_json(observation.boundingBox)}];
    }
    reply(@{@"text": [text componentsJoinedByString:@"\n"],
            @"lines": lines,
            @"total": @(request.results.count),
            @"truncated": @((BOOL)(request.results.count > lines.count))}, nil);
  });
}

static void detect_barcodes(NSDictionary *args, DshNativeReply reply) {
  VNDetectBarcodesRequest *request = [[VNDetectBarcodesRequest alloc] init];
  with_vision(args[@"path"], reply, @[request], ^{
    NSMutableArray *codes = [NSMutableArray array];
    for (VNBarcodeObservation *observation in request.results) {
      if (codes.count >= kMaxItems) break;
      [codes addObject:@{@"payload": observation.payloadStringValue ?: @"",
                         @"symbology": observation.symbology,
                         @"box": box_json(observation.boundingBox)}];
    }
    reply(@{@"codes": codes}, nil);
  });
}

static void classify(NSDictionary *args, DshNativeReply reply) {
  VNClassifyImageRequest *request = [[VNClassifyImageRequest alloc] init];
  with_vision(args[@"path"], reply, @[request], ^{
    // No confidence threshold. Vision reports well over a thousand labels with a
    // long tail of near-zero scores, and the obvious move is to cut the tail —
    // but any cut is a number we invented, and "is 0.09 relevant here" is the
    // caller's question, not ours. What is left is a count cap, which is about
    // the size of the reply rather than about which answers are any good; the
    // confidence comes along so the caller can draw its own line.
    NSArray *sorted = [request.results sortedArrayUsingComparator:
                       ^NSComparisonResult(VNClassificationObservation *a, VNClassificationObservation *b) {
      return [@(b.confidence) compare:@(a.confidence)];
    }];
    NSMutableArray *labels = [NSMutableArray array];
    for (VNClassificationObservation *observation in sorted) {
      if (labels.count >= kMaxLabels) break;
      [labels addObject:@{@"label": observation.identifier, @"confidence": @(observation.confidence)}];
    }
    reply(@{@"labels": labels,
            @"total": @(sorted.count),
            @"truncated": @((BOOL)(sorted.count > labels.count))}, nil);
  });
}

static void detect_faces(NSDictionary *args, DshNativeReply reply) {
  VNDetectFaceRectanglesRequest *request = [[VNDetectFaceRectanglesRequest alloc] init];
  with_vision(args[@"path"], reply, @[request], ^{
    NSMutableArray *faces = [NSMutableArray array];
    for (VNFaceObservation *observation in request.results) {
      if (faces.count >= kMaxItems) break;
      [faces addObject:@{@"box": box_json(observation.boundingBox)}];
    }
    // Count and position only. Nothing here says who anyone is.
    reply(@{@"faces": faces, @"count": @(faces.count)}, nil);
  });
}

static NSString *ocr_pdf_page(PDFPage *pdfPage, NSArray<NSString *> *languages) {
  CGRect bounds = [pdfPage boundsForBox:kPDFDisplayBoxMediaBox];
  if (bounds.size.width <= 0 || bounds.size.height <= 0) return @"";
  CGFloat maxDim = MAX(bounds.size.width, bounds.size.height);
  CGFloat scale = MIN(2.0, 2000.0 / MAX(maxDim, 1.0));
  CGSize targetSize = CGSizeMake(MAX(1.0, floor(bounds.size.width * scale)),
                                 MAX(1.0, floor(bounds.size.height * scale)));
  UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
  fmt.scale = 1.0;
  fmt.opaque = YES;
  UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:targetSize format:fmt];
  UIImage *rendered = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
    [[UIColor whiteColor] setFill];
    [ctx fillRect:CGRectMake(0, 0, targetSize.width, targetSize.height)];
    CGContextRef cg = ctx.CGContext;
    CGContextTranslateCTM(cg, 0, targetSize.height);
    CGContextScaleCTM(cg, scale, -scale);
    CGContextTranslateCTM(cg, -bounds.origin.x, -bounds.origin.y);
    [pdfPage drawWithBox:kPDFDisplayBoxMediaBox toContext:cg];
  }];
  CGImageRef cgImage = rendered.CGImage;
  if (cgImage == NULL) return @"";

  VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
  request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
  request.recognitionLanguages = languages;
  request.usesLanguageCorrection = YES;

  VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cgImage options:@{}];
  NSError *err = nil;
  if (![handler performRequests:@[request] error:&err]) return @"";

  NSMutableArray<NSString *> *lines = [NSMutableArray array];
  for (VNRecognizedTextObservation *obs in request.results) {
    VNRecognizedText *best = [obs topCandidates:1].firstObject;
    if (best.string.length > 0) [lines addObject:best.string];
  }
  return [lines componentsJoinedByString:@"\n"];
}

static void extract_pdf(NSDictionary *args, DshNativeReply reply) {
  NSString *path = args[@"path"];
  if (![path isKindOfClass:NSString.class] || path.length == 0) {
    reply(nil, @"this operation needs a 'path' to a PDF file");
    return;
  }
  char real[4096];
  if (dsh_root_real(path.fileSystemRepresentation, real, sizeof(real)) != 0) {
    reply(nil, [NSString stringWithFormat:@"'%@' is not a path this app can reach", path]);
    return;
  }
  NSURL *url = [NSURL fileURLWithPath:@(real)];
  BOOL allowOcr = [args[@"ocr"] isKindOfClass:NSNumber.class] ? [args[@"ocr"] boolValue] : YES;
  NSInteger maxPages = [args[@"maxPages"] isKindOfClass:NSNumber.class] ? [args[@"maxPages"] integerValue] : 200;
  if (maxPages < 1) maxPages = 1;
  if (maxPages > 500) maxPages = 500;
  NSInteger maxOcrPages = [args[@"maxOcrPages"] isKindOfClass:NSNumber.class] ? [args[@"maxOcrPages"] integerValue] : 40;
  if (maxOcrPages < 0) maxOcrPages = 0;
  if (maxOcrPages > 80) maxOcrPages = 80;
  NSInteger startPage = [args[@"startPage"] isKindOfClass:NSNumber.class] ? [args[@"startPage"] integerValue] : 1;
  NSInteger endPage = [args[@"endPage"] isKindOfClass:NSNumber.class] ? [args[@"endPage"] integerValue] : 0;
  NSArray *langArg = args[@"languages"];
  NSArray<NSString *> *languages = [langArg isKindOfClass:NSArray.class] && langArg.count > 0
                                   ? langArg : @[@"zh-Hans", @"zh-Hant", @"en-US"];

  dispatch_async(vision_queue(), ^{
    PDFDocument *doc = [[PDFDocument alloc] initWithURL:url];
    if (doc == nil) {
      reply(nil, [NSString stringWithFormat:@"'%@' could not be opened as a PDF", path]);
      return;
    }
    NSInteger total = (NSInteger)doc.pageCount;
    NSInteger from = MAX(1, startPage);
    NSInteger to = from <= total ? from + MIN(total - from, maxPages - 1) : total;
    if (endPage > 0) to = MIN(to, endPage);
    NSMutableArray<NSDictionary *> *pages = [NSMutableArray array];
    NSMutableArray<NSString *> *sections = [NSMutableArray array];
    NSInteger ocrPages = 0;
    NSInteger ocrAttempts = 0;

    for (NSInteger pageNum = from; pageNum <= to; pageNum++) {
      @autoreleasepool {
        PDFPage *pdfPage = [doc pageAtIndex:(NSUInteger)(pageNum - 1)];
        if (pdfPage == nil) continue;
        NSString *raw = [pdfPage.string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        BOOL usedOcr = NO;
        if (allowOcr && raw.length < 24 && ocrAttempts < maxOcrPages) {
          ocrAttempts++;
          NSString *ocrText = [ocr_pdf_page(pdfPage, languages) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
          if (ocrText.length > raw.length) {
            raw = ocrText;
            usedOcr = YES;
            ocrPages++;
          }
        }
        [pages addObject:@{@"page": @(pageNum), @"text": raw, @"ocr": @(usedOcr)}];
        if (raw.length > 0) {
          [sections addObject:[NSString stringWithFormat:@"[第 %ld 页]\n%@", (long)pageNum, raw]];
        }
      }
    }

    NSString *title = nil;
    NSDictionary *attrs = doc.documentAttributes;
    if ([attrs[PDFDocumentTitleAttribute] isKindOfClass:NSString.class]) {
      title = [attrs[PDFDocumentTitleAttribute] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    reply(@{@"pageCount": @(total),
            @"title": title.length > 0 ? title : @"",
            @"pages": pages,
            @"ocrPages": @(ocrPages),
            @"ocrAttempts": @(ocrAttempts),
            @"text": [sections componentsJoinedByString:@"\n\n"]}, nil);
  });
}

// Render one page at the requested DPI. Keep the drawing box and rotation
// consistent through the PDF transform and cap the bitmap before allocation.
static void render_pdf_page(NSDictionary *args, DshNativeReply reply) {
  NSString *path = args[@"path"];
  NSNumber *pageNumber = args[@"page"];
  NSNumber *dpiNumber = args[@"dpi"] ?: @144;
  NSString *format = args[@"format"] ?: @"png";
  if (![path isKindOfClass:NSString.class] || !path.length ||
      ![pageNumber isKindOfClass:NSNumber.class] || ![dpiNumber isKindOfClass:NSNumber.class] ||
      ![format isKindOfClass:NSString.class] ||
      (![@"png" isEqualToString:format] && ![@"jpeg" isEqualToString:format])) {
    reply(nil, @"PDF render requires path, a one-based page number, DPI, and png or jpeg");
    return;
  }
  double page = pageNumber.doubleValue;
  double dpi = dpiNumber.doubleValue;
  if (!isfinite(page) || page != floor(page) || page < 1 || page > INT32_MAX ||
      !isfinite(dpi) || dpi != floor(dpi) || dpi < 36 || dpi > 300) {
    reply(nil, @"Page must be a positive integer and DPI must be an integer from 36 to 300");
    return;
  }
  char real[4096];
  if (dsh_root_real(path.fileSystemRepresentation, real, sizeof(real)) != 0) {
    reply(nil, @"The PDF is outside the filesystem available to Firefly");
    return;
  }
  NSURL *url = [NSURL fileURLWithPath:@(real)];
  dispatch_async(vision_queue(), ^{
    @autoreleasepool {
      NSNumber *size;
      NSNumber *regular;
      if (![url getResourceValue:&size forKey:NSURLFileSizeKey error:NULL] ||
          ![url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:NULL] ||
          !regular.boolValue || size.unsignedLongLongValue > 20 * 1024 * 1024) {
        reply(nil, @"PDF render requires a regular file no larger than 20 MiB");
        return;
      }
      CGPDFDocumentRef pdf = CGPDFDocumentCreateWithURL((__bridge CFURLRef)url);
      if (!pdf) {
        reply(nil, @"The file could not be opened as a PDF");
        return;
      }
      if (CGPDFDocumentIsEncrypted(pdf) || (size_t)page > CGPDFDocumentGetNumberOfPages(pdf)) {
        CGPDFDocumentRelease(pdf);
        reply(nil, @"The PDF is encrypted or the requested page is out of range");
        return;
      }
      CGPDFPageRef source = CGPDFDocumentGetPage(pdf, (size_t)page);
      if (!source) {
        CGPDFDocumentRelease(pdf);
        reply(nil, @"The PDF page could not be opened");
        return;
      }
      CGRect box = CGPDFPageGetBoxRect(source, kCGPDFCropBox);
      BOOL sideways = CGPDFPageGetRotationAngle(source) % 180 != 0;
      double width = ceil((sideways ? box.size.height : box.size.width) * dpi / 72);
      double height = ceil((sideways ? box.size.width : box.size.height) * dpi / 72);
      if (!isfinite(width) || !isfinite(height) || width < 1 || height < 1 ||
          width > 4096 || height > 4096 || width * height > 6000000) {
        CGPDFDocumentRelease(pdf);
        reply(nil, @"Page exceeds the 6-megapixel render limit. Try a lower DPI");
        return;
      }
      CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
      CGContextRef canvas = CGBitmapContextCreate(NULL, (size_t)width, (size_t)height, 8, 0, rgb,
                                                  kCGImageAlphaNoneSkipLast);
      CGColorSpaceRelease(rgb);
      if (!canvas) {
        CGPDFDocumentRelease(pdf);
        reply(nil, @"Could not allocate the PDF bitmap");
        return;
      }
      CGRect target = CGRectMake(0, 0, width, height);
      CGContextSetRGBFillColor(canvas, 1, 1, 1, 1);
      CGContextFillRect(canvas, target);
      CGContextConcatCTM(canvas, CGPDFPageGetDrawingTransform(source, kCGPDFCropBox, target, 0, true));
      CGContextDrawPDFPage(canvas, source);
      CGImageRef pixels = CGBitmapContextCreateImage(canvas);
      CGContextRelease(canvas);
      CGPDFDocumentRelease(pdf);
      UIImage *image = pixels ? [UIImage imageWithCGImage:pixels] : nil;
      if (pixels) CGImageRelease(pixels);
      BOOL jpeg = [format isEqualToString:@"jpeg"];
      NSData *encoded = image ? (jpeg ? UIImageJPEGRepresentation(image, 0.82) : UIImagePNGRepresentation(image)) : nil;
      if (!encoded.length || encoded.length > 16 * 1024 * 1024) {
        reply(nil, @"The PDF page could not be encoded within the image size limit");
        return;
      }
      reply(@{@"page": pageNumber, @"dpi": dpiNumber, @"width": @(width), @"height": @(height),
              @"mediaType": jpeg ? @"image/jpeg" : @"image/png",
              @"data": [encoded base64EncodedStringWithOptions:0]}, nil);
    }
  });
}

void dsh_native_vision(NSString *op, NSDictionary *args, DshNativeReply reply) {
  if ([op isEqualToString:@"text"]) { recognize_text(args, reply); return; }
  if ([op isEqualToString:@"barcodes"]) { detect_barcodes(args, reply); return; }
  if ([op isEqualToString:@"classify"]) { classify(args, reply); return; }
  if ([op isEqualToString:@"faces"]) { detect_faces(args, reply); return; }
  if ([op isEqualToString:@"pdf"]) { extract_pdf(args, reply); return; }
  if ([op isEqualToString:@"pdf-page"]) { render_pdf_page(args, reply); return; }
  // Unreachable: the dispatcher checked `op` against the table first.
  reply(nil, [NSString stringWithFormat:@"vision has no operation '%@'", op]);
}
