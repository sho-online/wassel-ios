// واصل — native iPhone client (Stage B).
// No web view. WebSocket to the worker, AVAudioEngine for playback and capture,
// CallKit for the incoming call on the lock screen, background audio mode so it
// keeps running with the screen off.
//
// Wire protocol, same as the web page and the Android gateway:
//   wss://<host>/api/ws?code=CODE&role=phone     JSON control messages + binary PCM frames
//   POST /api/cmd?code=CODE                      JSON command to the gateway (answer, hangup, mute, dtmf)
//   POST /api/uplink?code=CODE                   raw 16 kHz mono PCM16 frames from this phone's mic
// Incoming audio frames are 16 kHz mono PCM16 little endian.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CallKit/CallKit.h>
#import <UserNotifications/UserNotifications.h>
#import <execinfo.h>
#import <signal.h>
#import <fcntl.h>
#import <unistd.h>

static NSString *const kHost = @"wassel.nada3tia-1100.workers.dev";

// ---------------------------------------------------------------- log & crash
// Everything that goes wrong is written to Documents/wassel.log, and a crash
// appends its signal and backtrace there before the app dies. One button on the
// main screen uploads that file, so a bad first run comes back with a reason
// instead of silence.

static int gLogFd = -1;
static NSString *gLogPath = nil;

static NSString *WasselLogPath(void) {
    if (gLogPath) return gLogPath;
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (!docs) docs = NSTemporaryDirectory();
    gLogPath = [docs stringByAppendingPathComponent:@"wassel.log"];
    return gLogPath;
}

static void WasselLogv(NSString *fmt, va_list ap) {
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    NSLog(@"[wassel] %@", msg);
    NSString *path = WasselLogPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    if (attrs && [attrs fileSize] > 200 * 1024) [fm removeItemAtPath:path error:nil];
    if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return;
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [f stringFromDate:[NSDate date]], msg];
    [fh seekToEndOfFile];
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

static void WasselLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    WasselLogv(fmt, ap);
    va_end(ap);
}

static void WasselCrashSignal(int sig) {
    const char *name = "?";
    switch (sig) {
        case SIGABRT: name = "SIGABRT"; break;
        case SIGSEGV: name = "SIGSEGV"; break;
        case SIGBUS:  name = "SIGBUS"; break;
        case SIGILL:  name = "SIGILL"; break;
        case SIGFPE:  name = "SIGFPE"; break;
        case SIGPIPE: name = "SIGPIPE"; break;
        case SIGTRAP: name = "SIGTRAP"; break;
        default: break;
    }
    if (gLogFd >= 0) {
        char buf[160];
        int n = snprintf(buf, sizeof buf, "\n*** CRASH %d %s ***\n", sig, name);
        if (n > 0) write(gLogFd, buf, (size_t)n);
        void *frames[64];
        int count = backtrace(frames, 64);
        if (count > 0) backtrace_symbols_fd(frames, count, gLogFd);
        write(gLogFd, "*** END CRASH ***\n", 19);
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static void WasselExceptionHandler(NSException *e) {
    if (gLogFd < 0) return;
    NSString *s = [NSString stringWithFormat:@"\n*** EXCEPTION %@: %@\n%@\n*** END EXCEPTION ***\n",
                   e.name, e.reason,
                   [[e callStackSymbols] componentsJoinedByString:@"\n"]];
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (d.length) write(gLogFd, d.bytes, d.length);
}

static void WasselInstallCrashHandlers(void) {
    NSString *path = WasselLogPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
    if (gLogFd < 0) gLogFd = open([path fileSystemRepresentation], O_WRONLY | O_APPEND | O_CREAT, 0644);
    NSSetUncaughtExceptionHandler(&WasselExceptionHandler);
    int sigs[] = { SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGPIPE, SIGTRAP };
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) signal(sigs[i], WasselCrashSignal);
}

static NSString *WasselLogText(void) {
    NSString *s = [NSString stringWithContentsOfFile:WasselLogPath() encoding:NSUTF8StringEncoding error:nil];
    return s ?: @"(السجل فاضي)";
}

// A marker file that exists while the app is running. If it is still there on the
// next launch, the previous run died without ever reaching the background, so the
// old log is uploaded automatically — a crash before the screen even draws still
// comes back with a reason.
static NSString *WasselFlagPath(void) {
    return [[WasselLogPath() stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"running.flag"];
}

static void WasselUploadLog(NSString *code, NSString *note) {
    NSString *text = [NSString stringWithFormat:@"%@\n%@\n--- app %@ | ios %@ | device %@\n",
                      note ?: @"", WasselLogText(),
                      [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?",
                      [[UIDevice currentDevice] systemVersion], [[UIDevice currentDevice] model]];
    NSData *body = [text dataUsingEncoding:NSUTF8StringEncoding];
    NSString *url = [NSString stringWithFormat:@"https://%@/api/log?code=%@", kHost, code.length ? code : @"NONE"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST";
    [req setValue:@"text/plain; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = body;
    req.timeoutInterval = 25;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSLog(@"[wassel] log upload status=%ld err=%@", (long)[(NSHTTPURLResponse *)r statusCode], e.localizedDescription);
    }] resume];
}

// declared in full below, used by the websocket client
@interface WasselSmsStore : NSObject
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *messages;
+ (instancetype)shared;
- (void)load;
- (void)addEvent:(NSDictionary *)event;
- (void)send:(NSString *)body to:(NSString *)addr;
- (NSArray<NSDictionary *> *)threads;
- (NSArray<NSDictionary *> *)messagesFor:(NSString *)addr;
- (void)askForNotifications;
@end

// ---------------------------------------------------------------- audio bus

@interface WasselAudio : NSObject
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioPlayerNode *player;
@property (nonatomic, strong) AVAudioConverter *captureConverter;
@property (nonatomic, strong) NSMutableData *captureBuffer;
@property (nonatomic, copy) void (^onFrame)(NSData *pcm);
@property (nonatomic) BOOL running;
- (BOOL)start;
- (void)stop;
- (void)playPCM:(NSData *)pcm;
- (void)setMuted:(BOOL)muted;
@end

@implementation WasselAudio {
    BOOL _muted;
    dispatch_queue_t _uplinkQueue;
}

- (instancetype)init {
    if ((self = [super init])) {
        _captureBuffer = [NSMutableData data];
        _uplinkQueue = dispatch_queue_create("wassel.uplink", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (BOOL)start {
    if (self.running) return YES;

    AVAudioSession *session = [AVAudioSession sharedInstance];
    if (session.recordPermission != AVAudioSessionRecordPermissionGranted) {
        __weak typeof(self) weakSelf = self;
        [session requestRecordPermission:^(BOOL granted) {
            NSLog(@"Wassel: mic permission granted=%d", granted);
            if (granted) dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf start]; });
        }];
        if (session.recordPermission == AVAudioSessionRecordPermissionDenied) {
            NSLog(@"Wassel: mic denied, capture stays off");
            return NO;
        }
    }
    NSError *err = nil;
    [session setCategory:AVAudioSessionCategoryPlayAndRecord
                    mode:AVAudioSessionModeVoiceChat
                 options:AVAudioSessionCategoryOptionDefaultToSpeaker |
                         AVAudioSessionCategoryOptionAllowBluetooth
                   error:&err];
    [session setActive:YES error:&err];
    if (err) NSLog(@"Wassel: session %@", err);

    self.engine = [[AVAudioEngine alloc] init];
    self.player = [[AVAudioPlayerNode alloc] init];
    [self.engine attachNode:self.player];

    // play the 16 kHz mono stream as it arrives; the engine resamples for us
    AVAudioFormat *streamFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:16000 channels:1];
    [self.engine connect:self.player to:self.engine.mainMixerNode format:streamFormat];

    NSError *e2 = nil;
    BOOL started = NO;
    @try {
        started = [self.engine startAndReturnError:&e2];
    } @catch (NSException *ex) {
        NSLog(@"Wassel: engine threw %@", ex);
        started = NO;
    }
    if (!started) {
        NSLog(@"Wassel: engine failed %@", e2);
        return NO;
    }
    [self.player play];

    // capture
    AVAudioInputNode *input = self.engine.inputNode;
    AVAudioFormat *inFormat = [input inputFormatForBus:0];
    if (inFormat.sampleRate > 0) {
        AVAudioFormat *outFormat = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                                                   sampleRate:16000
                                                                     channels:1
                                                                  interleaved:YES];
        self.captureConverter = [[AVAudioConverter alloc] initFromFormat:inFormat toFormat:outFormat];
        __weak typeof(self) weakSelf = self;
        @try {
            [input installTapOnBus:0 bufferSize:3200 format:inFormat block:^(AVAudioPCMBuffer *buf, AVAudioTime *when) {
                [weakSelf handleTap:buf format:outFormat];
            }];
        } @catch (NSException *ex) {
            NSLog(@"Wassel: mic tap failed: %@", ex);
        }
    }

    self.running = YES;
    return YES;
}

- (void)handleTap:(AVAudioPCMBuffer *)buffer format:(AVAudioFormat *)outFormat {
    if (_muted || !self.captureConverter) return;
    AVAudioFrameCount capacity = (AVAudioFrameCount)(buffer.frameLength * 16000 / buffer.format.sampleRate) + 64;
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:outFormat frameCapacity:capacity];
    if (!out) return;

    __block BOOL supplied = NO;
    NSError *err = nil;
    AVAudioConverterOutputStatus status = [self.captureConverter convertToBuffer:out
                                                                          error:&err
                                                             withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount inNumberOfPackets, AVAudioConverterInputStatus *outStatus) {
        if (supplied) {
            *outStatus = AVAudioConverterInputStatus_NoDataNow;
            return nil;
        }
        supplied = YES;
        *outStatus = AVAudioConverterInputStatus_HaveData;
        return buffer;
    }];
    if (status == AVAudioConverterOutputStatus_Error || out.frameLength == 0) return;

    NSData *data = [NSData dataWithBytes:out.int16ChannelData[0] length:out.frameLength * sizeof(int16_t)];
    [self.captureBuffer appendData:data];

    const NSUInteger frameBytes = 3200;  // 100 ms at 16 kHz mono PCM16
    while (self.captureBuffer.length >= frameBytes) {
        NSData *chunk = [self.captureBuffer subdataWithRange:NSMakeRange(0, frameBytes)];
        [self.captureBuffer replaceBytesInRange:NSMakeRange(0, frameBytes) withBytes:NULL length:0];
        if (self.onFrame) {
            NSData *copy = [chunk copy];
            void (^send)(void) = ^{ self.onFrame(copy); };
            dispatch_async(_uplinkQueue, send);
        }
    }
}

- (void)playPCM:(NSData *)pcm {
    if (!self.running || !self.player || pcm.length < 2) return;
    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:16000 channels:1];
    AVAudioFrameCount frames = (AVAudioFrameCount)(pcm.length / sizeof(int16_t));
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:frames];
    if (!buf) return;
    buf.frameLength = frames;
    const int16_t *src = (const int16_t *)pcm.bytes;
    float *dst = buf.floatChannelData[0];
    for (AVAudioFrameCount i = 0; i < frames; i++) dst[i] = (float)src[i] / 32768.0f;
    [self.player scheduleBuffer:buf completionHandler:nil];
}

- (void)setMuted:(BOOL)muted { _muted = muted; }

- (void)stop {
    if (self.engine) {
        [self.engine.inputNode removeTapOnBus:0];
        [self.engine stop];
    }
    self.engine = nil;
    self.player = nil;
    self.captureConverter = nil;
    [self.captureBuffer setLength:0];
    self.running = NO;
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:nil];
}

@end

// ---------------------------------------------------------------- client

@interface WasselClient : NSObject <NSURLSessionWebSocketDelegate>
@property (nonatomic, copy) NSString *code;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionWebSocketTask *task;
@property (nonatomic, strong) WasselAudio *audio;
@property (nonatomic, copy) void (^onStatus)(NSString *status);
@property (nonatomic, copy) void (^onEvent)(NSDictionary *event);
@property (nonatomic) BOOL connected;
- (instancetype)initWithCode:(NSString *)code;
- (void)connect;
- (void)disconnect;
- (void)send:(NSDictionary *)cmd;
@end

@implementation WasselClient

- (instancetype)initWithCode:(NSString *)code {
    if ((self = [super init])) {
        _code = [code copy];
        _audio = [[WasselAudio alloc] init];
        _session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]
                                                 delegate:self
                                            delegateQueue:[NSOperationQueue mainQueue]];
        __weak typeof(self) weakSelf = self;
        _audio.onFrame = ^(NSData *pcm) {
            [weakSelf postUplink:pcm];
        };
    }
    return self;
}

- (void)connect {
    if (self.task) return;
    NSString *url = [NSString stringWithFormat:@"wss://%@/api/ws?code=%@&role=phone", kHost, self.code];
    WasselLog(@"connect code=%@ url=%@", self.code, url);
    self.task = [self.session webSocketTaskWithURL:[NSURL URLWithString:url]];
    [self.task resume];
    [self receiveLoop];
    if (self.onStatus) self.onStatus(@"بوصّل...");
}

- (void)receiveLoop {
    __weak typeof(self) weakSelf = self;
    [self.task receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *message, NSError *error) {
        if (error) {
            weakSelf.connected = NO;
            WasselLog(@"ws error code=%ld %@", (long)error.code, error.localizedDescription);
            if (weakSelf.onStatus) weakSelf.onStatus(@"مش قادر أوصل بالسيرفر. اتأكد إن النت شغال وجرب تاني");
            weakSelf.task = nil;
            return;
        }
        if (message.type == NSURLSessionWebSocketMessageTypeData) {
            [weakSelf.audio playPCM:message.data];
        } else if (message.type == NSURLSessionWebSocketMessageTypeString) {
            [weakSelf handleText:message.string];
        }
        [weakSelf receiveLoop];
    }];
}

- (void)handleText:(NSString *)text {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *msg = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![msg isKindOfClass:[NSDictionary class]]) return;

    NSString *t = msg[@"t"];
    if ([t isEqualToString:@"hello"]) {
        self.connected = YES;
        if (self.onStatus) self.onStatus(@"متصل");
    }
    if (self.onEvent) self.onEvent(msg);

    if ([t isEqualToString:@"sms"]) {
        [[WasselSmsStore shared] addEvent:msg];
    }
    if ([t isEqualToString:@"answered"]) {
        [self.audio start];
    } else if ([t isEqualToString:@"ended"]) {
        [self.audio stop];
    }
}

- (void)send:(NSDictionary *)cmd {
    NSString *url = [NSString stringWithFormat:@"https://%@/api/cmd?code=%@", kHost, self.code];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:cmd options:0 error:nil];
    [[self.session dataTaskWithRequest:req] resume];
}

- (void)postUplink:(NSData *)pcm {
    NSString *url = [NSString stringWithFormat:@"https://%@/api/uplink?code=%@", kHost, self.code];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = pcm;
    [[self.session dataTaskWithRequest:req] resume];
}

- (void)disconnect {
    [self.task cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
    self.task = nil;
    self.connected = NO;
    [self.audio stop];
}

- (void)URLSession:(NSURLSession *)session
      webSocketTask:(NSURLSessionWebSocketTask *)webSocketTask
    didOpenWithProtocol:(NSString *)protocol {
    self.connected = YES;
    if (self.onStatus) self.onStatus(@"متصل");
}

- (void)URLSession:(NSURLSession *)session
      webSocketTask:(NSURLSessionWebSocketTask *)webSocketTask
 didCloseWithCode:(NSURLSessionWebSocketCloseCode)closeCode
           reason:(NSData *)reason {
    self.connected = NO;
    self.task = nil;
    WasselLog(@"ws closed code=%ld", (long)closeCode);
    if (self.onStatus) self.onStatus(@"الاتصال اتقفل. دوس اتصل بالسيرفر تاني");
}

@end

// ---------------------------------------------------------------- UI

@interface WasselViewController : UIViewController <CXProviderDelegate, UITextFieldDelegate>
@property (nonatomic, strong) WasselClient *client;
@property (nonatomic, readonly) WasselAudio *audio;
@property (nonatomic, strong) CXProvider *provider;
@property (nonatomic, strong) CXCallController *callController;
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) UITextField *codeField;
@property (nonatomic, strong) UIButton *connectButton;
@property (nonatomic, strong) UIButton *logButton;
@property (nonatomic, strong) UIButton *answerButton;
@property (nonatomic, strong) UIButton *hangupButton;
@property (nonatomic, strong) UIButton *muteButton;
@property (nonatomic, strong) UILabel *caller;
@property (nonatomic) BOOL muted;
@end

@implementation WasselViewController

- (WasselAudio *)audio { return self.client.audio; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.04 green:0.07 blue:0.13 alpha:1];
    [self buildUI];

    // CallKit is a convenience here, not the product: if it throws on a given
    // iOS build, the app must still open and show calls and messages.
    @try {
        CXProviderConfiguration *config = [[CXProviderConfiguration alloc] initWithLocalizedName:@"واصل"];
        config.supportsVideo = NO;
        config.maximumCallGroups = 1;
        config.maximumCallsPerCallGroup = 1;
        self.provider = [[CXProvider alloc] initWithConfiguration:config];
        [self.provider setDelegate:self queue:dispatch_get_main_queue()];
        self.callController = [[CXCallController alloc] init];
        WasselLog(@"CallKit ready");
    } @catch (NSException *e) {
        WasselLog(@"CallKit failed to start: %@ %@", e.name, e.reason);
        self.status.text = @"المكالمات مش هتظهر على شاشة القفل، بس الرسايل شغالة";
    }

    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:@"wassel.code"];
    if (saved.length) {
        self.codeField.text = saved;
        [self connect:nil];
    }
}

- (void)buildUI {
    CGFloat w = self.view.bounds.size.width;
    CGFloat y = 90;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w - 40, 40)];
    title.text = @"واصل";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:30];
    title.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:title];
    y += 44;

    // What this app is, in its own words: it relays from the phone that holds the
    // SIM. It does not hold a SIM itself. Kept on screen so the two jobs on this
    // phone are never confused.
    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w - 40, 32)];
    sub.text = @"بيوصلك بمكالمات ورسايل الشريحة اللي في التليفون التاني. مش شايل شريحة بنفسه.";
    sub.font = [UIFont systemFontOfSize:12];
    sub.textColor = [UIColor colorWithWhite:1 alpha:0.55];
    sub.numberOfLines = 2;
    sub.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:sub];
    y += 40;

    self.status = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w - 40, 30)];
    self.status.text = @"مش متصل";
    self.status.textColor = [UIColor lightGrayColor];
    self.status.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:self.status];
    y += 40;

    self.caller = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w - 40, 60)];
    self.caller.text = @"";
    self.caller.textColor = [UIColor whiteColor];
    self.caller.font = [UIFont boldSystemFontOfSize:24];
    self.caller.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:self.caller];
    y += 70;

    self.codeField = [[UITextField alloc] initWithFrame:CGRectMake(20, y, w - 40, 48)];
    self.codeField.placeholder = @"كود الوصل";
    self.codeField.textColor = [UIColor whiteColor];
    self.codeField.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    self.codeField.layer.cornerRadius = 12;
    self.codeField.textAlignment = NSTextAlignmentCenter;
    self.codeField.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    self.codeField.returnKeyType = UIReturnKeyDone;
    self.codeField.delegate = self;
    [self.view addSubview:self.codeField];
    y += 60;

    self.connectButton = [self button:@"اتصل بالسيرفر" y:y color:[UIColor colorWithRed:0.18 green:0.49 blue:0.96 alpha:1]];
    self.connectButton.frame = CGRectMake(20, y, w - 40, 52);
    [self.connectButton addTarget:self action:@selector(connect:) forControlEvents:UIControlEventTouchUpInside];
    y += 70;

    self.answerButton = [self button:@"رد" y:y color:[UIColor colorWithRed:0.12 green:0.56 blue:0.37 alpha:1]];
    self.answerButton.frame = CGRectMake(20, y, (w - 60) / 2, 56);
    [self.answerButton addTarget:self action:@selector(answer:) forControlEvents:UIControlEventTouchUpInside];
    self.hangupButton = [self button:@"اقفل" y:y color:[UIColor colorWithRed:0.56 green:0.17 blue:0.17 alpha:1]];
    self.hangupButton.frame = CGRectMake(20 + (w - 60) / 2 + 20, y, (w - 60) / 2, 56);
    [self.hangupButton addTarget:self action:@selector(hangup:) forControlEvents:UIControlEventTouchUpInside];
    y += 72;

    self.muteButton = [self button:@"كتم المايك" y:y color:[UIColor colorWithWhite:1 alpha:0.12]];
    self.muteButton.frame = CGRectMake(20, y, w - 40, 52);
    [self.muteButton addTarget:self action:@selector(toggleMute:) forControlEvents:UIControlEventTouchUpInside];
    y += 66;

    self.logButton = [self button:@"مشكلة؟ ابعت السجل" y:y color:[UIColor colorWithWhite:1 alpha:0.08]];
    self.logButton.frame = CGRectMake(20, y, w - 40, 44);
    self.logButton.titleLabel.font = [UIFont systemFontOfSize:15];
    [self.logButton addTarget:self action:@selector(sendLog:) forControlEvents:UIControlEventTouchUpInside];
}

- (UIButton *)button:(NSString *)title y:(CGFloat)y color:(UIColor *)color {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.backgroundColor = color;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    b.layer.cornerRadius = 14;
    [self.view addSubview:b];
    return b;
}

- (void)connect:(id)sender {
    NSString *code = [self.codeField.text uppercaseString];
    if (code.length < 3) {
        self.status.text = @"اكتب الكود الأول (3 حروف على الأقل)";
        WasselLog(@"connect refused: code too short (%lu)", (unsigned long)code.length);
        return;
    }
    [[NSUserDefaults standardUserDefaults] setObject:code forKey:@"wassel.code"];
    if (self.client) [self.client disconnect];
    self.client = [[WasselClient alloc] initWithCode:code];

    __weak typeof(self) weakSelf = self;
    self.client.onStatus = ^(NSString *status) {
        weakSelf.status.text = status;
    };
    self.client.onEvent = ^(NSDictionary *event) {
        [weakSelf handleEvent:event];
    };
    [self.client connect];
    self.status.text = @"بوصّل...";
}

- (void)shareLog {
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[ WasselLogText() ] applicationActivities:nil];
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)sendLog:(id)sender {
    NSString *code = [self.codeField.text uppercaseString];
    if (code.length < 3) code = [[NSUserDefaults standardUserDefaults] stringForKey:@"wassel.code"] ?: @"";
    NSString *info = [NSString stringWithFormat:@"\n--- app %@ | ios %@ | device %@\n",
                      [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?",
                      [[UIDevice currentDevice] systemVersion],
                      [[UIDevice currentDevice] model]];
    NSData *body = [[WasselLogText() stringByAppendingString:info] dataUsingEncoding:NSUTF8StringEncoding];
    NSString *url = [NSString stringWithFormat:@"https://%@/api/log?code=%@", kHost, code];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST";
    [req setValue:@"text/plain; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = body;
    req.timeoutInterval = 20;
    self.logButton.enabled = NO;
    [self.logButton setTitle:@"بابعت السجل..." forState:UIControlStateNormal];
    WasselLog(@"sending log (%lu bytes)", (unsigned long)body.length);
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger status = [(NSHTTPURLResponse *)r statusCode];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self2 = weakSelf;
            if (!self2) return;
            self2.logButton.enabled = YES;
            if (e || status != 200) {
                [self2.logButton setTitle:@"مش قادر يبعته، هنشرلك السجل" forState:UIControlStateNormal];
                [self2 shareLog];
            } else {
                [self2.logButton setTitle:@"وصلني السجل، شكرًا" forState:UIControlStateNormal];
            }
        });
    }] resume];
}

- (void)handleEvent:(NSDictionary *)event {
    NSString *t = event[@"t"];
    if ([t isEqualToString:@"ring"]) {
        NSString *who = event[@"name"];
        if (![who isKindOfClass:[NSString class]] || who.length == 0) who = event[@"num"];
        if (![who isKindOfClass:[NSString class]]) who = @"رقم مجهول";
        self.caller.text = who;
        [self reportIncomingCall:who];
    } else if ([t isEqualToString:@"answered"]) {
        self.status.text = @"المكالمة شغالة";
        [self.audio start];
    } else if ([t isEqualToString:@"ended"]) {
        self.status.text = @"المكالمة قفلت";
        [self.audio stop];
        self.caller.text = @"";
    }
}

- (void)reportIncomingCall:(NSString *)who {
    CXCallUpdate *update = [[CXCallUpdate alloc] init];
    update.remoteHandle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:who];
    update.localizedCallerName = who;
    update.hasVideo = NO;
    NSUUID *uuid = [NSUUID UUID];
    __weak typeof(self) weakSelf = self;
    [self.provider reportNewIncomingCallWithUUID:uuid
                                          update:update
                                      completion:^(NSError *error) {
        if (error) {
            NSLog(@"Wassel: CallKit refused: %@", error);
            weakSelf.status.text = @"CallKit رفض المكالمة";
        }
    }];
}

- (void)answer:(id)sender {
    [self.client send:@{ @"t": @"answer", @"ts": @([[NSDate date] timeIntervalSince1970] * 1000) }];
    [self.audio start];
    self.status.text = @"المكالمة شغالة";
}

- (void)hangup:(id)sender {
    [self.client send:@{ @"t": @"hangup", @"ts": @([[NSDate date] timeIntervalSince1970] * 1000) }];
    [self.audio stop];
    self.status.text = @"قفلت";
    self.caller.text = @"";
}

- (void)toggleMute:(id)sender {
    self.muted = !self.muted;
    [self.audio setMuted:self.muted];
    [self.muteButton setTitle:(self.muted ? @"شغّل المايك" : @"كتم المايك") forState:UIControlStateNormal];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

// CallKit
- (void)provider:(CXProvider *)provider performAnswerCallAction:(CXAnswerCallAction *)action {
    [self answer:nil];
    [action fulfill];
}

- (void)provider:(CXProvider *)provider performEndCallAction:(CXEndCallAction *)action {
    [self hangup:nil];
    [action fulfill];
}

- (void)provider:(CXProvider *)provider didActivateAudioSession:(AVAudioSession *)audioSession {
    [self.audio start];
}

- (void)provider:(CXProvider *)provider didDeactivateAudioSession:(AVAudioSession *)audioSession {
    [self.audio stop];
}

@end


// ---------------------------------------------------------------- messages

NSString *const kWasselSmsChanged = @"WasselSmsChanged";


@implementation WasselSmsStore

+ (instancetype)shared {
    static WasselSmsStore *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[WasselSmsStore alloc] init]; });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) _messages = [NSMutableArray array];
    return self;
}

- (NSString *)code {
    return [[NSUserDefaults standardUserDefaults] stringForKey:@"wassel.code"] ?: @"";
}

- (void)askForNotifications {
    UNUserNotificationCenter *c = [UNUserNotificationCenter currentNotificationCenter];
    [c requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                    completionHandler:^(BOOL granted, NSError *error) {
        WasselLog(@"notification permission granted=%d err=%@", granted, error.localizedDescription);
    }];
}

- (void)load {
    NSString *code = [self code];
    if (code.length < 3) return;
    NSString *url = [NSString stringWithFormat:@"https://%@/api/sms?code=%@", kHost, code];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:url]
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (!data) return;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *sms = json[@"sms"];
        if (![sms isKindOfClass:[NSArray class]]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.messages removeAllObjects];
            for (NSDictionary *m in sms) {
                if ([m isKindOfClass:[NSDictionary class]]) [self.messages addObject:m];
            }
            [[NSNotificationCenter defaultCenter] postNotificationName:kWasselSmsChanged object:nil];
        });
    }];
    [task resume];
}

- (void)addEvent:(NSDictionary *)event {
    NSString *addr = event[@"num"];
    NSString *body = event[@"body"];
    if (![addr isKindOfClass:[NSString class]]) addr = @"";
    if (![body isKindOfClass:[NSString class]]) body = @"";
    if (body.length == 0) return;

    NSDictionary *m = @{ @"addr": addr, @"body": body,
                         @"date": @([[NSDate date] timeIntervalSince1970] * 1000),
                         @"type": @1,
                         @"name": ([event[@"name"] isKindOfClass:[NSString class]] ? event[@"name"] : @"") };
    [self.messages insertObject:m atIndex:0];
    [[NSNotificationCenter defaultCenter] postNotificationName:kWasselSmsChanged object:nil];

    NSString *who = ([m[@"name"] length] ? m[@"name"] : addr);
    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = who.length ? who : @"رسالة جديدة";
    content.body = body;
    content.sound = [UNNotificationSound defaultSound];
    content.userInfo = @{ @"addr": addr };
    UNTimeIntervalNotificationTrigger *trigger = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:1 repeats:NO];
    UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:[[NSUUID UUID] UUIDString]
                                                                     content:content
                                                                     trigger:trigger];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:req withCompletionHandler:nil];
}

- (void)send:(NSString *)body to:(NSString *)addr {
    if (body.length == 0 || addr.length == 0) return;
    NSString *code = [self code];
    NSString *url = [NSString stringWithFormat:@"https://%@/api/cmd?code=%@", kHost, code];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"t": @"sms", @"to": addr, @"body": body }
                                                   options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req] resume];

    [self.messages insertObject:@{ @"addr": addr, @"body": body,
                                   @"date": @([[NSDate date] timeIntervalSince1970] * 1000),
                                   @"type": @2 } atIndex:0];
    [[NSNotificationCenter defaultCenter] postNotificationName:kWasselSmsChanged object:nil];
}

- (NSArray<NSDictionary *> *)messagesFor:(NSString *)addr {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *m in self.messages) {
        if ([m[@"addr"] isEqualToString:addr]) [out addObject:m];
    }
    return out;
}

- (NSArray<NSDictionary *> *)threads {
    NSMutableArray *order = [NSMutableArray array];
    NSMutableDictionary *latest = [NSMutableDictionary dictionary];
    for (NSDictionary *m in self.messages) {
        NSString *addr = m[@"addr"];
        if (![addr isKindOfClass:[NSString class]]) continue;
        if (!latest[addr]) { latest[addr] = m; [order addObject:addr]; }
    }
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *addr in order) [out addObject:latest[addr]];
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"date"] compare:a[@"date"]];
    }];
    return out;
}

@end

@interface WasselSmsListViewController : UITableViewController
@end

@implementation WasselSmsListViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"الرسايل";
    self.tableView.backgroundColor = [UIColor colorWithRed:0.04 green:0.07 blue:0.13 alpha:1];
    self.tableView.separatorColor = [UIColor colorWithWhite:1 alpha:0.08];
    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(refresh) forControlEvents:UIControlEventValueChanged];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reload) name:kWasselSmsChanged object:nil];
    [[WasselSmsStore shared] load];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[WasselSmsStore shared] load];
}

- (void)refresh { [[WasselSmsStore shared] load]; [self.refreshControl endRefreshing]; }
- (void)reload { [self.tableView reloadData]; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSInteger n = [WasselSmsStore shared].threads.count;
    return n ? n : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellId = @"smscell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellId];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellId];
    cell.backgroundColor = [UIColor clearColor];
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.detailTextLabel.textColor = [UIColor lightGrayColor];
    cell.detailTextLabel.numberOfLines = 1;

    NSArray *threads = [[WasselSmsStore shared] threads];
    if (threads.count == 0) {
        cell.textLabel.text = @"لسه مفيش رسايل";
        cell.detailTextLabel.text = @"اسحب لتحت للمزامنة";
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    NSDictionary *m = threads[indexPath.row];
    NSString *name = m[@"name"];
    cell.textLabel.text = ([name isKindOfClass:[NSString class]] && name.length) ? name : (m[@"addr"] ?: @"");
    cell.detailTextLabel.text = m[@"body"] ?: @"";
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSArray *threads = [[WasselSmsStore shared] threads];
    if (indexPath.row >= threads.count) return;
    NSDictionary *m = threads[indexPath.row];
    NSString *addr = m[@"addr"];
    if (![addr isKindOfClass:[NSString class]] || addr.length == 0) return;

    Class threadClass = NSClassFromString(@"WasselThreadViewController");
    if (!threadClass) return;
    UIViewController *vc = [[threadClass alloc] performSelector:@selector(initWithAddress:) withObject:addr];
    [self.navigationController pushViewController:vc animated:YES];
}

@end

@interface WasselThreadViewController : UIViewController <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>
@property (nonatomic, copy) NSString *addr;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UITextField *input;
- (instancetype)initWithAddress:(NSString *)addr;
@end

@implementation WasselThreadViewController

- (instancetype)initWithAddress:(NSString *)addr {
    if ((self = [super init])) _addr = [addr copy];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.addr;
    self.view.backgroundColor = [UIColor colorWithRed:0.04 green:0.07 blue:0.13 alpha:1];

    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;

    self.table = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, w, h - 64) style:UITableViewStylePlain];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.backgroundColor = [UIColor clearColor];
    self.table.separatorColor = [UIColor colorWithWhite:1 alpha:0.08];
    self.table.allowsSelection = NO;
    [self.view addSubview:self.table];

    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, h - 64, w, 64)];
    bar.backgroundColor = [UIColor colorWithWhite:1 alpha:0.06];
    [self.view addSubview:bar];

    self.input = [[UITextField alloc] initWithFrame:CGRectMake(70, 12, w - 82, 40)];
    self.input.placeholder = @"اكتب رسالة";
    self.input.textColor = [UIColor whiteColor];
    self.input.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    self.input.layer.cornerRadius = 18;
    self.input.delegate = self;
    self.input.returnKeyType = UIReturnKeySend;
    self.input.rightViewMode = UITextFieldViewModeAlways;
    [bar addSubview:self.input];

    UIButton *send = [UIButton buttonWithType:UIButtonTypeSystem];
    send.frame = CGRectMake(12, 12, 50, 40);
    [send setTitle:@"إرسال" forState:UIControlStateNormal];
    [send setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    send.backgroundColor = [UIColor colorWithRed:0.18 green:0.49 blue:0.96 alpha:1];
    send.layer.cornerRadius = 12;
    [send addTarget:self action:@selector(sendNow) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:send];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reload) name:kWasselSmsChanged object:nil];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)reload { [self.table reloadData]; [self scrollBottom]; }

- (void)scrollBottom {
    NSInteger n = [[WasselSmsStore shared] messagesFor:self.addr].count;
    if (n > 0) [self.table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:n - 1 inSection:0]
                                 atScrollPosition:UITableViewScrollPositionBottom animated:NO];
}

- (void)sendNow {
    NSString *body = self.input.text;
    if (body.length == 0) return;
    [[WasselSmsStore shared] send:body to:self.addr];
    self.input.text = @"";
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self sendNow];
    return YES;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [[WasselSmsStore shared] messagesFor:self.addr].count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellId = @"msgcell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellId];
        cell.backgroundColor = [UIColor clearColor];
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.textColor = [UIColor grayColor];
    }
    NSArray *msgs = [[WasselSmsStore shared] messagesFor:self.addr];
    NSDictionary *m = msgs[indexPath.row];
    BOOL inbound = [m[@"type"] integerValue] == 1;
    cell.textLabel.text = m[@"body"] ?: @"";
    cell.textLabel.textColor = inbound ? [UIColor whiteColor] : [UIColor colorWithRed:0.55 green:0.78 blue:1 alpha:1];
    cell.textLabel.textAlignment = inbound ? NSTextAlignmentRight : NSTextAlignmentLeft;
    NSNumber *ms = m[@"date"];
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:([ms doubleValue] > 100000000000.0 ? [ms doubleValue] / 1000.0 : [ms doubleValue])];
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"HH:mm";
    cell.detailTextLabel.text = [f stringFromDate:d];
    return cell;
}

@end

// ---------------------------------------------------------------- app

@interface WasselAppDelegate : UIResponder <UIApplicationDelegate, UNUserNotificationCenterDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation WasselAppDelegate

// Reaching the background means the app got past launch and its first real work.
// Clearing the marker here is what makes the next launch's crash upload meaningful.
- (void)applicationDidEnterBackground:(UIApplication *)application {
    [[NSFileManager defaultManager] removeItemAtPath:WasselFlagPath() error:nil];
    WasselLog(@"entered background");
}

- (void)applicationWillTerminate:(UIApplication *)application {
    [[NSFileManager defaultManager] removeItemAtPath:WasselFlagPath() error:nil];
    WasselLog(@"terminating");
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions options))completionHandler {
    completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound);
}

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    WasselInstallCrashHandlers();
    WasselLog(@"=== launch app %@ ios %@ device %@ ===",
              [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?",
              [[UIDevice currentDevice] systemVersion], [[UIDevice currentDevice] model]);

    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:WasselFlagPath()]) {
        [fm removeItemAtPath:WasselFlagPath() error:nil];
        NSString *savedCode = [[NSUserDefaults standardUserDefaults] stringForKey:@"wassel.code"] ?: @"";
        WasselLog(@"previous run never reached the background: uploading its log");
        WasselUploadLog(savedCode, @"--- previous run ended without reaching the background (crash or force-quit) ---");
    }
    [fm createFileAtPath:WasselFlagPath() contents:[NSData data] attributes:nil];
    @try {
        NSError *audioErr = nil;
        [session setCategory:AVAudioSessionCategoryPlayAndRecord
                        mode:AVAudioSessionModeVoiceChat
                     options:AVAudioSessionCategoryOptionDefaultToSpeaker |
                             AVAudioSessionCategoryOptionAllowBluetooth
                       error:&audioErr];
        if (audioErr) WasselLog(@"audio session category failed: %@", audioErr.localizedDescription);
        [session setActive:YES error:&audioErr];
        if (audioErr) WasselLog(@"audio session activate failed: %@", audioErr.localizedDescription);
        if (session.recordPermission == AVAudioSessionRecordPermissionUndetermined) {
            [session requestRecordPermission:^(BOOL granted) {
                WasselLog(@"mic permission granted=%d", granted);
            }];
        }
    } @catch (NSException *e) {
        WasselLog(@"audio session threw: %@ %@", e.name, e.reason);
    }

    [UNUserNotificationCenter currentNotificationCenter].delegate = self;

    UITabBarController *tabs = [[UITabBarController alloc] init];
    UINavigationController *callsNav = [[UINavigationController alloc] initWithRootViewController:[[WasselViewController alloc] init]];
    callsNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"المكالمات" image:[UIImage systemImageNamed:@"phone"] tag:0];
    UINavigationController *smsNav = [[UINavigationController alloc] initWithRootViewController:[[WasselSmsListViewController alloc] init]];
    smsNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"الرسايل" image:[UIImage systemImageNamed:@"message"] tag:1];
    tabs.viewControllers = @[ callsNav, smsNav ];

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = tabs;
    [self.window makeKeyAndVisible];
    [[WasselSmsStore shared] askForNotifications];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([WasselAppDelegate class]));
    }
}
