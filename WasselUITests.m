#import <XCTest/XCTest.h>

static NSString *const kCode = @"SIMTEST1";
static NSString *const kBase = @"https://wassel.nada3tia-1100.workers.dev";

@interface WasselUITests : XCTestCase
@end

@implementation WasselUITests

- (void)post:(NSString *)path body:(NSData *)body type:(NSString *)type {
    NSString *url = [NSString stringWithFormat:@"%@%@", kBase, path];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST";
    [req setValue:type forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = body;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSLog(@"CI post %@ -> %@ %@", path, r, e);
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC));
}

- (void)shot:(NSString *)name {
    XCUIScreen *screen = [XCUIScreen mainScreen];
    UIImage *img = screen.screenshot.image;
    NSData *png = UIImagePNGRepresentation(img);
    NSString *path = [NSString stringWithFormat:@"/api/shot?code=%@&name=%@", kCode, name];
    [self post:path body:png type:@"image/png"];
}

- (void)testFlow {
    XCUIApplication *app = [[XCUIApplication alloc] init];
    app.launchArguments = @[ @"-wassel.code", kCode ];
    [app launch];

    XCTAssertTrue([app waitForState:XCUIApplicationStateRunningForeground timeout:20], @"app did not reach the foreground");
    sleep(3);
    [self shot:@"01-launch"];

    // seed one incoming message through the real worker path
    NSData *body = [NSJSONSerialization dataWithJSONObject:@{ @"sms": @[ @{ @"addr": @"+201000000123", @"name": @"أحمد", @"body": @"الرسالة وصلت في نفس الثانية", @"date": @([[NSDate date] timeIntervalSince1970] * 1000), @"type": @1, @"key": [NSString stringWithFormat:@"ci-%f", [[NSDate date] timeIntervalSince1970]] } ] } options:0 error:nil];
    [self post:[NSString stringWithFormat:@"/api/sms?code=%@", kCode] body:body type:@"application/json"];
    sleep(3);
    [self shot:@"02-notification"];

    XCUIElement *smsTab = app.tabBars.buttons[@"الرسايل"];
    XCTAssertTrue([smsTab waitForExistenceWithTimeout:10], @"messages tab missing");
    [smsTab tap];
    sleep(2);
    [self shot:@"03-messages"];

    XCUIElement *firstCell = app.tables.cells.elementBoundByIndex(0);
    if ([firstCell waitForExistenceWithTimeout:8]) {
        [firstCell tap];
        sleep(2);
        [self shot:@"04-thread"];

        XCUIElement *field = app.textFields[@"اكتب رسالة"];
        if ([field waitForExistenceWithTimeout:6]) {
            [field tap];
            [field typeText:@"رد من الآيفون"];
            sleep(1);
            [self shot:@"05-typed"];
            XCUIElement *send = app.buttons[@"إرسال"];
            if ([send exists]) {
                [send tap];
                sleep(2);
                [self shot:@"06-sent"];
            }
        }
    }

    XCUIElement *callsTab = app.tabBars.buttons[@"المكالمات"];
    if ([callsTab waitForExistenceWithTimeout:6]) {
        [callsTab tap];
        sleep(1);
        [self shot:@"07-calls"];
    }
}

@end
