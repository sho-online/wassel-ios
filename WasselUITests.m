#import <XCTest/XCTest.h>
#import <unistd.h>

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
    req.timeoutInterval = 20;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSString *txt = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"";
        NSLog(@"CI post %@ -> %@ %@ %@", path, r, e, txt);
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC));
}

- (void)shot:(NSString *)name {
    XCUIScreen *screen = [XCUIScreen mainScreen];
    UIImage *img = screen.screenshot.image;
    NSData *png = UIImagePNGRepresentation(img);
    NSLog(@"CI shot %@ bytes=%lu", name, (unsigned long)png.length);
    [self post:[NSString stringWithFormat:@"/api/shot?code=%@&name=%@", kCode, name] body:png type:@"image/png"];
}

- (void)dismissSystemAlerts {
    XCUIApplication *sb = [[XCUIApplication alloc] initWithBundleIdentifier:@"com.apple.springboard"];
    NSArray *labels = @[ @"Allow", @"OK", @"السماح", @"موافق", @"Allow While Using App" ];
    for (int i = 0; i < 8; i++) {
        BOOL tapped = NO;
        for (NSString *l in labels) {
            XCUIElement *b = sb.buttons[l];
            if (b.exists && b.isHittable) { [b tap]; NSLog(@"CI: dismissed alert via %@", l); tapped = YES; break; }
        }
        if (!tapped) {
            XCUIElement *alert = sb.alerts.firstMatch;
            if (alert.exists) {
                XCUIElement *b = alert.buttons.firstMatch;
                if (b.exists && b.isHittable) { [b tap]; NSLog(@"CI: dismissed alert via first button"); tapped = YES; }
            }
        }
        if (!tapped) break;
        sleep(1);
    }
}

- (void)waitForeground:(XCUIApplication *)app {
    for (int i = 0; i < 60; i++) {
        if (app.state == XCUIApplicationStateRunningForeground) return;
        sleep(1);
    }
}

- (void)testFlow {
    XCUIApplication *app = [[XCUIApplication alloc] init];
    app.launchArguments = @[ @"-wassel.code", kCode ];
    [app launch];
    [self waitForeground:app];
    NSLog(@"CI: app state after launch = %ld", (long)app.state);
    sleep(1);
    [self shot:@"01-launch"];

    sleep(3);
    NSLog(@"CI: app state 4s after launch = %ld", (long)app.state);
    [self shot:@"02-after-4s"];

    if (app.state != XCUIApplicationStateRunningForeground) {
        NSLog(@"CI: the app is no longer in the foreground; recording the screen and stopping");
        [self shot:@"03-app-gone"];
        return;
    }

    [self dismissSystemAlerts];
    sleep(2);
    [self shot:@"04-after-permissions"];

    NSDictionary *seed = @{ @"sms": @[ @{ @"addr": @"+201000000123", @"name": @"أحمد",
        @"body": @"الرسالة وصلت في نفس الثانية",
        @"date": @([[NSDate date] timeIntervalSince1970] * 1000), @"type": @1,
        @"key": [NSString stringWithFormat:@"ci-%f", [[NSDate date] timeIntervalSince1970]] } ] };
    NSData *body = [NSJSONSerialization dataWithJSONObject:seed options:0 error:nil];
    [self post:[NSString stringWithFormat:@"/api/sms?code=%@", kCode] body:body type:@"application/json"];
    sleep(5);
    [self shot:@"05-notification"];

    XCUIElement *smsTab = app.tabBars.buttons[@"الرسايل"];
    XCTAssertTrue([smsTab waitForExistenceWithTimeout:15], @"messages tab missing");
    [smsTab tap];
    sleep(3);
    [self shot:@"06-messages"];

    XCUIElement *cell = app.tables.cells.firstMatch;
    if ([cell waitForExistenceWithTimeout:12]) {
        [cell tap];
        sleep(3);
        [self shot:@"07-thread"];

        XCUIElement *field = app.textFields[@"اكتب رسالة"];
        if (!field.exists) field = app.textFields.firstMatch;
        if ([field waitForExistenceWithTimeout:8]) {
            [field tap];
            [field typeText:@"hi from iphone"];
            sleep(2);
            [self shot:@"08-typed"];
            XCUIElement *send = app.buttons[@"إرسال"];
            if (!send.exists) send = app.buttons[@"Send"];
            if (send.exists) {
                [send tap];
                sleep(3);
                [self shot:@"09-sent"];
            } else {
                NSLog(@"CI: send button not found");
            }
        } else {
            NSLog(@"CI: reply field not found");
        }
    } else {
        NSLog(@"CI: no message cell found");
    }

    XCUIElement *callsTab = app.tabBars.buttons[@"المكالمات"];
    if ([callsTab waitForExistenceWithTimeout:8]) {
        [callsTab tap];
        sleep(2);
        [self shot:@"10-calls"];
    }
    NSLog(@"CI: flow finished");
}

// A second run of the app: if the first one died, the app uploads its previous
// log to the server on this launch, by itself. That is the report we want.
- (void)testZZRelaunch {
    XCUIApplication *app = [[XCUIApplication alloc] init];
    app.launchArguments = @[ @"-wassel.code", kCode ];
    [app launch];
    sleep(6);
    [self shot:@"99-relaunch"];
    NSLog(@"CI: relaunch state = %ld", (long)app.state);
}

@end
