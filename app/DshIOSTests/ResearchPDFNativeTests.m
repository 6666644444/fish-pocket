#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>
#include <string.h>
#import "../../native/ios-native/dsh_ios_native.h"

@interface ResearchPDFNativeTests : XCTestCase
@end

@implementation ResearchPDFNativeTests

- (void)testExplicitRangeAndBlankScansRespectSeparatePageBudgets {
  UIGraphicsPDFRenderer *renderer = [[UIGraphicsPDFRenderer alloc] initWithBounds:CGRectMake(0, 0, 200, 200)];
  NSData *pdf = [renderer PDFDataWithActions:^(UIGraphicsPDFRendererContext *context) {
    for (NSInteger page = 1; page <= 6; page++) {
      [context beginPage];
      // Keep the pages present in the PDF without giving Vision any text.
      [UIColor.whiteColor setFill];
      UIRectFill(CGRectMake(0, 0, 200, 200));
    }
  }];
  NSURL *file = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
      URLByAppendingPathComponent:[[[NSUUID UUID] UUIDString] stringByAppendingPathExtension:@"pdf"]];
  NSError *writeError = nil;
  BOOL wrotePDF = [pdf writeToURL:file options:NSDataWritingAtomic error:&writeError];
  XCTAssertTrue(wrotePDF, @"%@", writeError);
  if (!wrotePDF) return;
  [self addTeardownBlock:^{ [[NSFileManager defaultManager] removeItemAtURL:file error:NULL]; }];

  XCTestExpectation *done = [self expectationWithDescription:@"native PDF extraction returned"];
  dsh_native_vision(@"pdf", @{@"path": file.path, @"startPage": @2, @"endPage": @6,
                             @"maxPages": @3, @"maxOcrPages": @1},
                    ^(NSDictionary *result, NSString *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(result[@"pageCount"], @6);
    XCTAssertEqualObjects([result[@"pages"] valueForKey:@"page"], (@[@2, @3, @4]));
    XCTAssertEqualObjects(result[@"ocrAttempts"], @1);
    XCTAssertEqualObjects(result[@"ocrPages"], @0);
    [done fulfill];
  });
  [self waitForExpectationsWithTimeout:15 handler:nil];
}

- (void)testNativePageImageRespectsPageDPIAndEncoding {
  UIGraphicsPDFRenderer *renderer = [[UIGraphicsPDFRenderer alloc] initWithBounds:CGRectMake(0, 0, 72, 144)];
  NSData *pdf = [renderer PDFDataWithActions:^(UIGraphicsPDFRendererContext *context) {
    [context beginPage];
    [UIColor.redColor setFill];
    UIRectFill(CGRectMake(0, 0, 72, 144));
    [context beginPage];
    [UIColor.blueColor setFill];
    UIRectFill(CGRectMake(0, 0, 72, 144));
  }];
  NSURL *file = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
      URLByAppendingPathComponent:[[[NSUUID UUID] UUIDString] stringByAppendingPathExtension:@"pdf"]];
  XCTAssertTrue([pdf writeToURL:file atomically:YES]);
  [self addTeardownBlock:^{ [[NSFileManager defaultManager] removeItemAtURL:file error:NULL]; }];
  XCTestExpectation *png = [self expectationWithDescription:@"page 2 at 144 DPI"];
  XCTestExpectation *jpeg = [self expectationWithDescription:@"page 1 at 72 DPI"];
  XCTestExpectation *unavailable = [self expectationWithDescription:@"reject out of range"];
  dsh_native_vision(@"pdf-page", @{@"path": file.path, @"page": @2}, ^(NSDictionary *result, NSString *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(result[@"page"], @2);
    XCTAssertEqualObjects(result[@"dpi"], @144);
    XCTAssertEqualObjects(result[@"mediaType"], @"image/png");
    NSData *bytes = [[NSData alloc] initWithBase64EncodedString:result[@"data"] ?: @"" options:0];
    XCTAssertTrue(bytes.length >= 8 && memcmp(bytes.bytes, "\x89PNG\r\n\x1a\n", 8) == 0);
    UIImage *image = [UIImage imageWithData:bytes];
    XCTAssertEqual(image.size.width, 144);
    XCTAssertEqual(image.size.height, 288);
    [png fulfill];
  });
  dsh_native_vision(@"pdf-page", @{@"path": file.path, @"page": @1, @"dpi": @72, @"format": @"jpeg"},
                    ^(NSDictionary *result, NSString *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(result[@"mediaType"], @"image/jpeg");
    NSData *bytes = [[NSData alloc] initWithBase64EncodedString:result[@"data"] ?: @"" options:0];
    XCTAssertTrue(bytes.length >= 3 && memcmp(bytes.bytes, "\xff\xd8\xff", 3) == 0);
    UIImage *image = [UIImage imageWithData:bytes];
    XCTAssertEqual(image.size.width, 72);
    XCTAssertEqual(image.size.height, 144);
    [jpeg fulfill];
  });
  dsh_native_vision(@"pdf-page", @{@"path": file.path, @"page": @3},
                    ^(NSDictionary *result, NSString *error) {
    XCTAssertNil(result);
    XCTAssertTrue([error containsString:@"out of range"]);
    [unavailable fulfill];
  });
  [self waitForExpectationsWithTimeout:15 handler:nil];
}

@end
