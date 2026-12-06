#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>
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

@end
