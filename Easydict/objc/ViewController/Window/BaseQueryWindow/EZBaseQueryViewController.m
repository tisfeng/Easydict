//
//  MainTabViewController.m
//  Easydict
//
//  Created by tisfeng on 2022/11/3.
//  Copyright © 2022 izual. All rights reserved.
//

#import "EZBaseQueryViewController.h"
#import <Easydict-Swift.h>
#import "EZBaseQueryWindow.h"
#import "EZQueryView.h"
#import "EZResultView.h"
#import "EZSelectLanguageCell.h"
#import "EZCoordinateUtils.h"
#import "EZEnumTypes.h"
#import "EZAudioPlayer.h"
#import "EZTableRowView.h"
#import "EZQueryTableView.h"
#import "EZSchemeParser.h"
#import "DictionaryKit.h"
#import "EZWebViewManager.h"


static NSString *const EZQueryViewId = @"EZQueryViewId";
static NSString *const EZSelectLanguageCellId = @"EZSelectLanguageCellId";
static NSString *const EZResultViewId = @"EZResultViewId";

static NSString *const EZColumnId = @"EZColumnId";
static NSUInteger const EZQueryHistoryLimit = 50;
static NSTimeInterval const EZWindowHeightCoalescingInterval = 0.08;
static NSTimeInterval const EZWindowHeightAnimationDuration = 0.18;

// Ordered by precedence when multiple rows grow in one window layout pass.
typedef NS_ENUM(NSInteger, EZResultGrowth) {
    EZResultGrowthNone,
    EZResultGrowthIncremental,
    EZResultGrowthBatch,
};

typedef NS_ENUM(NSUInteger, EZQueryHistoryPosition) {
    EZQueryHistoryPositionGap,
    EZQueryHistoryPositionEntry,
    EZQueryHistoryPositionDraft,
};

static NSString *const kDCSActiveDictionariesChangedDistributedNotification = @"kDCSActiveDictionariesChangedDistributedNotification";

/// Execute block on main thread safely.
static void dispatch_block_on_main_safely(dispatch_block_t block) {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

/// Compare frames with a tolerance to avoid tiny floating-point oscillations.
static BOOL ez_frame_equal_with_tolerance(CGRect lhs, CGRect rhs, CGFloat tolerance) {
    return ABS(CGRectGetMinX(lhs) - CGRectGetMinX(rhs)) <= tolerance &&
        ABS(CGRectGetMinY(lhs) - CGRectGetMinY(rhs)) <= tolerance &&
        ABS(CGRectGetWidth(lhs) - CGRectGetWidth(rhs)) <= tolerance &&
        ABS(CGRectGetHeight(lhs) - CGRectGetHeight(rhs)) <= tolerance;
}

static BOOL EZCanRecordQueryHistory(NSObject *session) {
    return session != nil && session == MyConfiguration.shared.queryHistorySession;
}

@interface EZBaseQueryViewController () <NSTableViewDelegate, NSTableViewDataSource, WKNavigationDelegate>

@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSTableView *tableView;
@property (nonatomic, strong) NSTableColumn *column;

@property (nonatomic, strong) EZQueryView *queryView;
@property (nonatomic, strong) EZSelectLanguageCell *selectLanguageCell;

// queryText is self.queryModel.queryText;
@property (nonatomic, copy, readonly) NSString *queryText;
@property (nonatomic, strong) NSArray<NSString *> *serviceTypeIds;
@property (nonatomic, strong) NSArray<EZQueryService *> *services;
@property (nonatomic, strong, readwrite) EZQueryModel *queryModel;
@property (nonatomic, strong) NSMutableArray<EZQueryHistoryEntry *> *queryHistory;
// A gap index is the insertion point between entries, including the end of the list.
@property (nonatomic, assign) NSUInteger queryHistoryIndex;
@property (nonatomic, assign) EZQueryHistoryPosition queryHistoryPosition;

@property (nonatomic, strong) EZQueryService *firstService;

@property (nonatomic, strong) EZQueryService *defaultTTSService;
@property (nonatomic, strong) EZQueryService *youdaoService;

@property (nonatomic, strong) EZDetectManager *detectManager;
@property (nonatomic, strong) EZAudioPlayer *audioPlayer;
@property (nonatomic, strong) EZSchemeParser *schemeParser;

@property (nonatomic, assign) BOOL isUpdatingWindowFrameInternally;
@property (nonatomic, assign) BOOL windowHeightUpdateScheduled;
@property (nonatomic, assign) BOOL needsWindowHeightUpdate;
@property (nonatomic, assign) BOOL isUpdatingRowHeights;
@property (nonatomic, assign) CGFloat lastLayoutWidth;
@property (nonatomic, assign) EZResultGrowth pendingResultGrowth;
@property (nonatomic, assign) EZResultGrowth inputResultGrowth;
@property (nonatomic, assign) QueryWindowStreamingStage streamingGrowthStage;

@property (nonatomic, assign) BOOL isInputFieldCellVisible;
@property (nonatomic, assign) BOOL isSelectLanguageCellVisible;

@property (nonatomic, assign) NSInteger inputFieldCellIndex;     // always 0
@property (nonatomic, assign) NSInteger selectLanguageCellIndex; // 0 or 1

@property (nonatomic, strong) MyConfiguration *config;
@property (nonatomic, strong) id fontSizeObserver;

@end

@implementation EZBaseQueryViewController

/// !!!: Must init with a type, update NSNotification need window type.
- (instancetype)init {
    return [self initWithWindowType:EZWindowTypeFixed];
}

- (instancetype)initWithWindowType:(EZWindowType)type {
    MMLogInfo(@"init EZBaseQueryViewController with type: %@", @(type));
    if (self = [super init]) {
        self.windowType = type;
        [self setupUI];
        [self setupData];
        [self updateWindowHeight];
    }
    return self;
}

/// 用代码创建 NSViewController 貌似不会自动创建 view，需要手动初始化
- (void)loadView {
    CGRect frame = [[EZLayoutManager shared] windowFrameWithType:self.windowType];
    self.view = [[NSView alloc] initWithFrame:frame];
    self.view.wantsLayer = YES;
    self.view.layer.cornerRadius = EZCornerRadius_8;
    self.view.layer.masksToBounds = YES;
    [self.view executeLight:^(NSView *_Nonnull x) {
        x.layer.backgroundColor = [NSColor ez_mainViewBgLightColor].CGColor;
    } dark:^(NSView *_Nonnull x) {
        x.layer.backgroundColor = [NSColor ez_mainViewBgDarkColor].CGColor;
    }];
}


- (void)viewDidLoad {
    [super viewDidLoad];
}

- (void)viewWillAppear {
    [super viewWillAppear];

    // The window may still have the frame saved from the last session; fit it before it is on screen.
    if (!self.isUpdatingWindowFrameInternally) {
        [self applyWindowHeightAnimated:NO];
    }

    [EZAnalyticsService logWindowAppear:self.windowType];
}


- (void)setupData {
    self.queryModel = [[EZQueryModel alloc] init];
    self.queryHistory = [NSMutableArray array];
    self.config = MyConfiguration.shared;

    self.detectManager = [EZDetectManager managerWithModel:self.queryModel];

    [self setupServices:[self latestServices]];
    [self resetQueryAndResults];

    [self updateWindowConfiguration:nil];
}

- (void)setupUI {
    [self tableView];

    mm_weakify(self);
    [self setResizeWindowBlock:^{
        mm_strongify(self);

        // Height-only animation changes the viewport, not the content layout.
        // Recheck a deferred width change when the window animation completes.
        if (self.isUpdatingWindowFrameInternally) {
            return;
        }

        CGFloat width = self.scrollView.contentSize.width;
        if (fabs(width - self.lastLayoutWidth) < EZLayoutGeometryTolerance_0_5) {
            return;
        }
        self.lastLayoutWidth = width;

        [self setNeedUpdateIframeHeightForAllResults];

        [self reloadTableViewDataWithoutWindowHeightUpdate:^{
            // Update query view height manually, and update cell height.
            CGFloat queryViewHeight = [self.queryView heightOfQueryView];
            if (queryViewHeight) {
                self.queryModel.queryViewHeight = queryViewHeight;

                if (self.isInputFieldCellVisible) {
                    NSIndexSet *firstIndexSet = [NSIndexSet indexSetWithIndex:0];
                    [self updateRowHeightsWithoutAnimation:firstIndexSet];
                }
            }

            [self updateWindowHeight];
        }];
    }];


    NSNotificationCenter *defaultCenter = [NSNotificationCenter defaultCenter];

    [defaultCenter addObserver:self
                      selector:@selector(handleServiceUpdate:)
                          name:NSNotification.serviceHasUpdated
                        object:nil];

    [defaultCenter addObserver:self
                      selector:@selector(clearQueryHistory:)
                          name:NSNotification.queryHistoryCleared
                        object:nil];
    [defaultCenter addObserver:self
                      selector:@selector(removeQueryHistoryRecord:)
                          name:NSNotification.queryHistoryRecordRemoved
                        object:nil];

    [defaultCenter addObserver:self
                      selector:@selector(queryHistoryPreferenceChanged:)
                          name:NSNotification.queryHistoryPreferenceChanged
                        object:nil];

    [defaultCenter addObserver:self
                      selector:@selector(boundsDidChangeNotification:)
                          name:NSViewBoundsDidChangeNotification
                        object:[self.scrollView contentView]];

    // ???: FIX [dcs_error] kDCSActiveDictionariesChangedDistributedNotification catched, but it seems does not work.
    [defaultCenter addObserver:self
                      selector:@selector(activeDictionariesChanged:)
                          name:kDCSActiveDictionariesChangedDistributedNotification
                        object:nil];

    self.fontSizeObserver = [defaultCenter addObserverForName:NSNotification.didChangeFontSize
                               object:nil
                                queue:NSOperationQueue.mainQueue
                           usingBlock:^(NSNotification *_Nonnull notification) {
                               mm_strongify(self);
                               [self reloadTableViewData:^{
                                   [self updateTableViewHeight];
                               }];
                           }];

    [defaultCenter addObserver:self
                      selector:@selector(modifyAppLanguage:)
                          name:NSNotification.languagePreferenceChanged
                        object:nil];

    [defaultCenter addObserver:self
                      selector:@selector(updateWindowConfiguration:)
                          name:NSNotification.didChangeWindowConfiguration
                        object:nil];

    // Observe for max window height settings changes
    [defaultCenter addObserver:self
                      selector:@selector(updateWindowHeight)
                          name:NSNotification.maxWindowHeightSettingsChanged
                        object:nil];
}

- (void)updateWindowConfiguration:(NSNotification *)notification {
    UpdateNotificationInfo *info = notification.object;
    if (info && info.windowType != self.windowType) {
        return;
    }

    self.queryModel.queryViewHeight = [self miniQueryViewHeight];

    self.isInputFieldCellVisible = [self.config showInputTextFieldWithKey:WindowConfigurationKeyInputFieldCellVisible
                                                               windowType:self.windowType];
    self.isSelectLanguageCellVisible = [self.config showInputTextFieldWithKey:WindowConfigurationKeySelectLanguageCellVisible
                                                                   windowType:self.windowType];

    self.inputFieldCellIndex = 0;
    self.selectLanguageCellIndex = self.isInputFieldCellVisible ? 1 : 0;

    [self reloadTableViewData:nil];
}

- (void)modifyAppLanguage:(NSNotification *)notification {
    [self.tableView reloadData];
}

- (void)setupServices:(NSArray *)allServices {
    NSMutableArray *serviceTypeIds = [NSMutableArray array];
    NSMutableArray *services = [NSMutableArray array];

    self.youdaoService = nil;
    _defaultTTSService = nil;
    EZServiceType defaultTTSServiceType = self.config.defaultTTSServiceType;

    for (EZQueryService *service in allServices) {
        if (service.enabled) {
            [self resetService:service];

            [services addObject:service];
            [serviceTypeIds addObject:service.serviceTypeWithUniqueIdentifier];
        }

        EZServiceType serviceType = service.serviceType;
        if ([serviceType isEqualToString:EZServiceTypeYoudao]) {
            self.youdaoService = service;
        }

        if ([serviceType isEqualToString:defaultTTSServiceType]) {
            _defaultTTSService = service;
        }
    }
    self.services = services;
    self.serviceTypeIds = serviceTypeIds;

    self.audioPlayer = [[EZAudioPlayer alloc] init];
    if (!self.youdaoService) {
        self.youdaoService = [EZLocalStorage.shared service:EZServiceTypeYoudao windowType:self.windowType];
    }
}

- (void)dealloc {
    MMLogInfo(@"dealloc: %@", self);

    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_fontSizeObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_fontSizeObserver];
    }
}

#pragma mark - NSNotificationCenter

- (void)activeDictionariesChanged:(NSNotification *)notification {
    MMLogInfo(@"Active dictionaries changed: %@", notification);
}

- (void)handleServiceUpdate:(NSNotification *)notification {
    NSDictionary *userInfo = notification.userInfo;
    EZWindowType windowType = [userInfo[UserInfoKey.windowType] integerValue];
    NSString *serviceType = userInfo[UserInfoKey.serviceType];
    BOOL autoQuery = [userInfo[UserInfoKey.autoQuery] boolValue];

    MMLogInfo(@"handle service update notification: %@, userInfo: %@", serviceType, userInfo);

    if ([serviceType length] != 0) {
        [self updateService:serviceType autoQuery:autoQuery];
        return;
    }

    if (!userInfo || windowType == self.windowType || windowType == EZWindowTypeNone) {
        NSArray<EZQueryService *> *latestServices = [self latestServices];
        if (userInfo && windowType == self.windowType && !autoQuery) {
            NSMutableArray<NSString *> *latestServiceTypeIds = [NSMutableArray arrayWithCapacity:latestServices.count];
            for (EZQueryService *service in latestServices) {
                [latestServiceTypeIds addObject:service.serviceTypeWithUniqueIdentifier];
            }
            if ([latestServiceTypeIds isEqualToArray:self.serviceTypeIds]) {
                return;
            }
        }

        NSObject *historySession = MyConfiguration.shared.queryHistorySession;
        [self resetAllCellWithServices:latestServices completion:^{
            if (autoQuery) {
                [self resetResultGrowth];
                [self queryCurrentModelWithHistorySession:historySession];
            }
        }];
    }
}

- (void)boundsDidChangeNotification:(NSNotification *)notification {
    if (self.isUpdatingWindowFrameInternally || self.isUpdatingRowHeights) {
        return;
    }
    // TODO: need to optimize. Manually update the cell height, because the reused cell will not self-adjust the height.
    //    [self updateAllResultCellHeightIfNeed];
    [self updateTableViewHeight];
}

#pragma mark - Getter && Setter

- (NSScrollView *)scrollView {
    if (!_scrollView) {
        NSScrollView *scrollView = [[NSScrollView alloc] initWithFrame:self.view.bounds];
        [self.view addSubview:scrollView];
        _scrollView = scrollView;

        scrollView.wantsLayer = YES;
        scrollView.layer.cornerRadius = EZCornerRadius_8;
        [scrollView executeLight:^(NSScrollView *scrollView) {
            scrollView.backgroundColor = [NSColor ez_mainViewBgLightColor];
        } dark:^(NSScrollView *scrollView) {
            scrollView.backgroundColor = [NSColor ez_mainViewBgDarkColor];
        }];

        [scrollView mas_makeConstraints:^(MASConstraintMaker *make) {
            make.top.equalTo(self.view).offset(0);
            make.left.right.bottom.equalTo(self.view);

            CGSize miniWindowSize = [EZLayoutManager.shared minimumWindowSize:self.windowType];
            make.width.mas_greaterThanOrEqualTo(miniWindowSize.width);
            make.height.mas_greaterThanOrEqualTo(miniWindowSize.height);
        }];

        scrollView.hasVerticalScroller = YES;
        scrollView.verticalScroller.controlSize = NSControlSizeSmall;
        [scrollView setAutomaticallyAdjustsContentInsets:NO];

        CGFloat bottomInset = EZHorizontalCellSpacing_10 - EZVerticalCellSpacing_7 / 2;
        scrollView.contentInsets = NSEdgeInsetsMake(0, 0, bottomInset, 0);
    }
    return _scrollView;
}

- (NSTableView *)tableView {
    if (!_tableView) {
        NSTableView *tableView = [[EZQueryTableView alloc] initWithFrame:self.scrollView.bounds];
        _tableView = tableView;
        tableView.wantsLayer = YES;
        tableView.layer.drawsAsynchronously = YES;

        [tableView executeLight:^(NSTableView *tableView) {
            tableView.backgroundColor = [NSColor ez_mainViewBgLightColor];
        } dark:^(NSTableView *tableView) {
            tableView.backgroundColor = [NSColor ez_mainViewBgDarkColor];
        }];

        tableView.style = NSTableViewStylePlain;

        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:EZColumnId];
        self.column = column;
        column.resizingMask = NSTableColumnUserResizingMask | NSTableColumnAutoresizingMask;
        [tableView addTableColumn:column];

        tableView.delegate = self;
        tableView.dataSource = self;
        // Don't let clicks on the table body steal first responder from the input
        // text view, which interrupts typing. Cell subviews (the input field and
        // selectable result text) keep their own first-responder behavior.
        tableView.refusesFirstResponder = YES;
        tableView.rowHeight = 40;
        [tableView setAutoresizesSubviews:YES];
        [tableView setColumnAutoresizingStyle:NSTableViewUniformColumnAutoresizingStyle];

        tableView.headerView = nil;
        tableView.intercellSpacing = CGSizeMake(2 * EZHorizontalCellSpacing_10, EZVerticalCellSpacing_7);
        tableView.gridColor = NSColor.clearColor;
        self.scrollView.documentView = tableView;
        [tableView sizeLastColumnToFit]; // must put in the end
    }
    return _tableView;
}

- (EZSchemeParser *)schemeParser {
    if (!_schemeParser) {
        _schemeParser = [[EZSchemeParser alloc] init];
    }
    return _schemeParser;
}

- (EZAudioPlayer *)audioPlayer {
    if (!_audioPlayer) {
        _audioPlayer = [[EZAudioPlayer alloc] init];
    }
    return _audioPlayer;
}

- (void)setInputText:(NSString *)inputText {
    [self setInputText:inputText preservingHistoryCardQueryEnablement:NO];
}

- (void)setInputText:(NSString *)inputText preservingHistoryCardQueryEnablement:(BOOL)preserveHistoryCardQueryEnablement {
    NSString *previousQueryText = self.queryText;
    // !!!: Rewrite property copy setter. Avoid text being affected.
    _inputText = [inputText copy];
    self.queryModel.inputText = _inputText;

    if (!preserveHistoryCardQueryEnablement && ![previousQueryText isEqualToString:self.queryText]) {
        [self clearHistoryCardQueryEnablement];
    }

    [self updateQueryViewModelAndDetectedLanguage:self.queryModel];
}

- (NSString *)queryText {
    NSString *queryText = self.queryModel.queryText;
    return queryText;
}

- (EZQueryService *)defaultTTSService {
    EZServiceType defaultTTSServiceType = self.config.defaultTTSServiceType;
    if (![_defaultTTSService.serviceType isEqualToString:defaultTTSServiceType]) {
        _defaultTTSService = [QueryServiceFactory.shared serviceWithTypeId:defaultTTSServiceType];
    }
    return _defaultTTSService;
}

#pragma mark - Public Methods

/// Recreate the query model and rebind dependent managers for background OCR.
- (void)resetQueryModelForBackgroundOCR {
    [self.detectManager cancelOCR];
    EZQueryModel *model = [[EZQueryModel alloc] init];
    model.userSourceLanguage = MyConfiguration.shared.fromLanguage;
    model.userTargetLanguage = MyConfiguration.shared.toLanguage;
    model.queryViewHeight = [self miniQueryViewHeight];
    [self bindQueryModel:model];

    if (self.queryView) {
        self.queryView.queryModel = model;
    }

    if (self.selectLanguageCell) {
        self.selectLanguageCell.queryModel = model;
    }
}

- (void)bindQueryModel:(EZQueryModel *)model {
    self.queryModel = model;
    self.detectManager = [EZDetectManager managerWithModel:model];
    for (EZQueryService *service in self.services) {
        service.queryModel = model;
    }
}

/// Before starting query text, close all result view.
- (void)startQueryText:(NSString *)text {
    [self startQueryText:text actionType:self.queryModel.actionType];
}

- (void)startQueryText:(NSString *)text actionType:(EZActionType)actionType {
    [self startQueryText:text actionType:actionType continuingOCR:NO
          historySession:MyConfiguration.shared.queryHistorySession];
}

- (void)startQueryText:(NSString *)text
           actionType:(EZActionType)actionType
        continuingOCR:(BOOL)continuingOCR
       historySession:(nullable NSObject *)historySession {
    MMLogInfo(@"query actionType: %@", actionType);

    if ([text  ns_trim].length == 0) {
        MMLogWarn(@"query text is empty");
        return;
    }

    if (!continuingOCR) {
        [self resetResultGrowth];
    }
    [self.detectManager cancelOCR];
    [self.queryView startLoadingAnimation:NO];
    if (![text isEqualToString:self.inputText]) {
        [self.queryView resetFormulaPreview];
    }
    if (![actionType isEqualToString:EZActionTypeOCRQuery] && ![actionType isEqualToString:EZActionTypePasteboardOCR]) {
        self.queryModel.ocrImage = nil;
    }
    self.inputText = text;
    self.queryModel.actionType = actionType;
    self.queryView.isTypingChinese = NO;

    if ([self handleEasydictScheme:text]) {
        return;
    }

    [self leaveDisplayedQueryHistoryEntry];

    EZQueryModel *queryModel = self.queryModel;
    // Close all resultView before querying new text.
    [self closeAllResultView:^{
        if (self.queryModel == queryModel && [self.inputText isEqualToString:text]) {
            [self queryCurrentModelWithHistorySession:historySession];
        }
    }];
}

/// Handle Easydict scheme.
- (BOOL)handleEasydictScheme:(NSString *)text {
    BOOL isEasydictScheme = [self.schemeParser isEasydictScheme:text];
    if (!isEasydictScheme) {
        return NO;
    }

    [self.schemeParser openURLScheme:text completion:^(BOOL isSuccess, NSString *_Nullable returnValue, NSString *_Nullable actionKey) {
        NSString *message = isSuccess
            ? NSLocalizedString(@"toast.url_scheme.success", nil)
            : NSLocalizedString(@"toast.url_scheme.failed", nil);
        if (returnValue.length > 0) {
            message = returnValue;
        }

        [EZToastBridge showMessage:message
                              kind:isSuccess ? EZToastKindSuccess : EZToastKindError
                            screen:self.view.window.screen];

        if (!isSuccess) {
            return;
        }

        [self clearInput];

        // If write, need to update.
        if (actionKey && [self.schemeParser isWriteActionKey:actionKey]) {
            // Besides current window, other pages need to be notified, such as the settings service page.
            [NSNotificationCenter.defaultCenter postServiceUpdateNotification];
        }
    }];

    return YES;
}

- (void)startOCRImage:(NSImage *)image
           actionType:(EZActionType)actionType
            autoQuery:(BOOL)autoQuery {
    [self startOCRImage:image
             actionType:actionType
              autoQuery:autoQuery
          captureScreen:nil
           capturePoint:CGPointZero];
}

- (void)startOCRImage:(NSImage *)image
           actionType:(EZActionType)actionType
            autoQuery:(BOOL)autoQuery
        captureScreen:(nullable NSScreen *)captureScreen
         capturePoint:(CGPoint)capturePoint {
    [self startOCRImage:image actionType:actionType autoQuery:autoQuery captureScreen:captureScreen
           capturePoint:capturePoint historySession:MyConfiguration.shared.queryHistorySession];
}

- (void)startOCRImage:(NSImage *)image
           actionType:(EZActionType)actionType
            autoQuery:(BOOL)autoQuery
        captureScreen:(nullable NSScreen *)captureScreen
         capturePoint:(CGPoint)capturePoint
       historySession:(nullable NSObject *)historySession {
    MMLogInfo(@"start OCR Image: %@, actionType: %@", @(image.size), actionType);
    MMLogInfo(@"ocr language: %@", self.queryModel.queryFromLanguage);

    [self cancelDelayDetectQueryText];
    [self resetResultGrowth];
    [self leaveDisplayedQueryHistoryEntry];
    if (self.queryModel.ocrImage != image) {
        [self clearHistoryCardQueryEnablement];
    }
    self.queryModel.actionType = actionType;
    EZStreamService *combinedService = autoQuery && ![actionType isEqualToString:EZActionTypeScreenshotOCR]
        ? [self.detectManager combinedOCRServiceIn:self.services] : nil;
    if (combinedService) {
        EZLanguage sourceLanguage = self.queryModel.queryFromLanguage;
        BOOL needsDetection = self.queryModel.needDetectLanguage;
        [self.detectManager cancelOCR];
        [self closeAllResultView:nil];
        [self setInputText:@"" preservingHistoryCardQueryEnablement:YES];
        // Clearing an empty query also resets detected language; preserve explicit OCR retry intent.
        if (!needsDetection) {
            self.queryModel.detectedLanguage = sourceLanguage;
        }
        self.queryModel.needDetectLanguage = needsDetection;
        self.firstService = nil;
        for (EZQueryService *service in self.services) {
            if (service.isQueryEnabled && service.enabledAutoQuery && service.supportedQueryType != EZQueryTextTypeNone) {
                self.firstService = service;
                [self autoCopyTranslatedTextOfService:service];
                break;
            }
        }
    }

    [self.queryView resetFormulaPreview];
    self.queryModel.ocrImage = image;

    self.queryView.isTypingChinese = NO;
    [self.queryView startLoadingAnimation:YES];

    EZResultGrowth combinedGrowth = combinedService.deliversIncrementalOCRTranslation ? EZResultGrowthIncremental : EZResultGrowthBatch;
    __block BOOL receivedOCRProgress = NO;
    __block __weak EZQueryHistoryEntry *ocrHistoryEntry = nil;
    mm_weakify(self);
    void (^progress)(NSString *) = ^(NSString *text) {
        mm_strongify(self);
        if (![actionType isEqualToString:EZActionTypeScreenshotOCR]) {
            [self.queryView startLoadingAnimation:NO];
            receivedOCRProgress = YES;
            self.inputResultGrowth = combinedService ? combinedGrowth : EZResultGrowthIncremental;
            self.inputText = text;
            [self.queryView enableStreamingFormulaPreview];
            self.inputResultGrowth = EZResultGrowthNone;
        }
    };
    void (^ocrCompletion)(EZQueryModel *, NSError *) = ^(EZQueryModel *queryModel, NSError *error) {
        mm_strongify(self);
        if ([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSUserCancelledError) {
            [self.queryView startLoadingAnimation:NO];
            return;
        }

        // !!!: inputText should be used here, not queryText, queryText may be modified, such as easydict://query?text=xxx
        NSString *inputText = queryModel.inputText;

        NSDictionary *dict = @{
            @"detectedLanguage" : queryModel.detectedLanguage,
            @"actionType" : actionType,
        };
        [EZAnalyticsService logEventWithName:@"ocr" parameters:dict];

        if (error) {
            [self.queryView startLoadingAnimation:NO];

            dispatch_block_on_main_safely(^{
                [EZToastBridge showOCRError:error screen:captureScreen ?: self.view.window.screen];
            });
            return;
        }

        if ([actionType isEqualToString:EZActionTypeScreenshotOCR]) {
            [inputText copyToPasteboard];

            dispatch_block_on_main_safely(^{
                [EZToastBridge showCopiedNear:capturePoint
                                     hasPoint:(captureScreen != nil)
                                       screen:captureScreen];
            });

            return;
        }


        if (![actionType isEqualToString:EZActionTypeScreenshotOCR]) {
            [self.queryView startLoadingAnimation:NO];

            self.inputResultGrowth = combinedService ? combinedGrowth :
                (receivedOCRProgress ? EZResultGrowthIncremental : EZResultGrowthBatch);
            self.inputText = inputText;

            // Show detected language, even auto
            self.queryModel.showAutoLanguage = YES;

            [self updateQueryTextAndParagraphStyle:inputText actionType:actionType];

            if (self.config.autoCopyOCRText) {
                [inputText copyToPasteboard];
            }

            [self.queryView highlightAllLinks];
            [self.queryView enableStreamingFormulaPreview];
            self.inputResultGrowth = EZResultGrowthNone;

            if ([self.inputText ns_isURL]) {
                // Append a whitespace to beautify the link.
                self.inputText = [self.inputText stringByAppendingString:@" "];

                return;
            }

            if (autoQuery) {
                if (combinedService && [combinedService canReuseOCRTranslationForModel:queryModel]) {
                    [self queryAllSerives:queryModel excludingService:combinedService historySession:historySession];
                    if (EZCanRecordQueryHistory(historySession)) {
                        ocrHistoryEntry = [self currentQueryHistoryEntry];
                    }
                } else {
                    [self startQueryText:inputText actionType:actionType continuingOCR:YES historySession:historySession];
                }
            }
        }
    };
    if (combinedService) {
        [self.detectManager ocrAndTranslateWithService:combinedService
                                             progress:progress
                                        ocrCompletion:ocrCompletion
                                          stateUpdate:^(EZQueryResult *result) {
            mm_strongify(self);
            [self updateCellWithResult:result reloadData:YES growth:EZResultGrowthNone];
        }
                                          translation:^(EZQueryResult *result, NSError *error) {
            mm_strongify(self);
            [self handleQueryResult:result error:error model:self.queryModel service:combinedService
                          queryText:result.queryText historySession:historySession growth:combinedGrowth
                       historyEntry:ocrHistoryEntry];
        }];
    } else {
        [self.detectManager ocrAndDetectTextWithProgress:progress completion:ocrCompletion];
    }
}

- (void)retryQueryWithLanguage:(EZLanguage)language {
    MMLogInfo(@"Retry query with language: %@", language);

    NSObject *historySession = MyConfiguration.shared.queryHistorySession;
    [self.audioPlayer stop];
    [self leaveDisplayedQueryHistoryEntry];

    // Reset query view height if we are retrying OCR query
    if (self.queryModel.ocrImage) {
        [self.detectManager cancelOCR];
        [self setInputText:@"" preservingHistoryCardQueryEnablement:YES];
    }

    // If has designated language, we don't need to detect language again.
    if ([language isEqualToString:EZLanguageAuto]) {
        self.queryModel.detectedLanguage = EZLanguageAuto;
        self.queryModel.needDetectLanguage = YES;
    } else {
        self.queryModel.detectedLanguage = language;
        self.queryModel.needDetectLanguage = NO;
    }

    EZQueryModel *queryModel = self.queryModel;
    [self closeAllResultView:^{
        if (self.queryModel == queryModel) {
            [self startQueryWithType:queryModel.actionType historySession:historySession];
        }
    }];
}

- (void)focusInputTextView {
    // Fix ⚠️: ERROR: Setting <EZTextView: 0x13d82c5d0> as the first responder for window <EZFixedQueryWindow: 0x11c607800>, but it is in a different window ((null))! This would eventually crash when the view is freed. The first responder will be set to nil.
    if (self.queryView.window == self.baseQueryWindow) {
        // Delay to make textView the first responder.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSTextView *textView = self.queryView.visibleTextView;
            [self.baseQueryWindow makeFirstResponder:textView];
            if (self.config.selectQueryTextWhenWindowActivate && textView == self.queryView.textView) {
                textView.selectedRange = NSMakeRange(0, self.inputText.length);
            }
        });
    }
}

- (void)cancelAutoQuery {
    [self.queryView cancelAutoQuery];
}

- (void)clearInput {
    [self.detectManager cancelOCR];
    [self.queryView startLoadingAnimation:NO];
    // Clear query text, detect language and clear button right now;
    self.queryModel.ocrImage = nil;
    self.inputText = @"";
    [self moveQueryHistoryToEnd];
    [self.queryView setAlertTextHidden:YES];

    [self.audioPlayer stop];
}

- (void)clearAll {
    [self clearInput];

    EZQueryModel *queryModel = self.queryModel;
    [self updateQueryCellWithCompletionHandler:^{
        if (self.queryModel != queryModel) {
            return;
        }
        [self closeAllResultView:^{
            if (self.queryModel == queryModel) {
                [self resetQueryAndResults];
            }
        }];
    }];

    self.queryView.clearButtonHidden = YES;
}

- (void)copyQueryText {
    [self.inputText ns_copyAndShowToast:YES];
}

- (void)copyFirstTranslatedText {
    if (self.firstService) {
        [self.firstService.result.copiedText ns_copyAndShowToast:YES];
    }
}

- (nullable EZQueryResult *)firstTranslatedResult {
    EZQueryResult *result = self.firstService.result;
    return [result.queryText isEqualToString:self.queryModel.queryText] ? result : nil;
}

- (nullable NSString *)firstTranslatedText {
    EZQueryResult *result = [self firstTranslatedResult];
    return result.copiedText.length > 0 ? result.copiedText : result.translatedText;
}

- (void)toggleTranslationLanguages {
    BOOL canSwap = [self.selectLanguageCell canToggleTranslationLanguages];
    BOOL bothAutomatic = [self.queryModel.userSourceLanguage isEqualToString:EZLanguageAuto] &&
        [self.queryModel.userTargetLanguage isEqualToString:EZLanguageAuto];
    if (canSwap || bothAutomatic) {
        BOOL isStreamingInProgress = self.firstService.isStream && !self.firstService.result.isStreamFinished;
        BOOL isResultReady = !self.firstService.result.isLoading && !isStreamingInProgress && !self.firstService.result.error;
        NSString *translatedText = isResultReady ? [self firstTranslatedText] : nil;
        if (bothAutomatic) {
            // Re-query the translation using Auto without changing language preferences.
            if ([translatedText ns_trim].length > 0) {
                self.queryModel.ocrImage = nil;
                [self startQueryText:translatedText actionType:EZActionTypeInputQuery];
            }
            return;
        }

        // Use the completed result's direction; shared language preferences may have changed.
        EZLanguage fromLanguage = self.firstService.result.from;
        EZLanguage toLanguage = self.firstService.result.to;
        BOOL hasReverseDirection = fromLanguage.length > 0 && toLanguage.length > 0 &&
            ![fromLanguage isEqualToString:EZLanguageAuto] &&
            ![toLanguage isEqualToString:EZLanguageAuto] &&
            ![fromLanguage isEqualToString:toLanguage];
        if ([translatedText ns_trim].length > 0 && hasReverseDirection) {
            self.queryModel.userSourceLanguage = fromLanguage;
            self.queryModel.userTargetLanguage = toLanguage;
            self.inputText = translatedText;
            self.queryModel.ocrImage = nil;
            self.queryModel.actionType = EZActionTypeInputQuery;
        }
    }

    [self.selectLanguageCell toggleTranslationLanguages];
}

- (void)stopPlayingQueryText {
    [self togglePlayQueryText:NO];
    [self stopAllResultAudio];
}

- (void)togglePlayQueryText {
    BOOL isPlaying = self.audioPlayer.isPlaying;
    [self togglePlayQueryText:!isPlaying];
}

- (void)togglePlayQueryText:(BOOL)play {
    if (!play) {
        [self.audioPlayer stop];
        return;
    }

    void (^playAudioBlock)(void) = ^{
        NSString *queryText = self.queryText;
        NSString *textLanguage = self.queryModel.queryFromLanguage;
        BOOL isEnglishWord = [queryText isEnglishWordWithLanguage:textLanguage];

        // If query text is an English word, prefer Youdao TTS for its high-quality
        // dictionary recordings. Users on slow or restricted networks can disable
        // this in Advanced settings to fall back to their default TTS service.
        BOOL preferYoudao = self.config.preferYoudaoTTSForEnglishWord;
        EZQueryService *ttsService = (isEnglishWord && preferYoudao) ? self.youdaoService : self.defaultTTSService;
        NSString *accent = self.config.pronunciation == EnglishPronunciationUk ? @"uk" : @"us";

        [self.audioPlayer playTextAudio:queryText
                               language:textLanguage
                                 accent:accent
                               audioURL:nil
                      designatedService:ttsService];
    };

    // Before playing audio, we should detect the query text language.
    if (self.queryModel.hasQueryFromLanguage) {
        playAudioBlock();
    } else {
        [self detectQueryText:^(NSString *_Nonnull language) {
            playAudioBlock();
        }];
    }
}

- (void)stopAllResultAudio {
    for (EZQueryService *service in self.services) {
        [service.audioPlayer stop];
    }
}

/// Update query text, auto adjust ParagraphStyle, and scroll to end of textView.
- (void)updateQueryTextAndParagraphStyle:(NSString *)text actionType:(EZActionType)queryType {
    if (![queryType isEqualToString:EZActionTypeOCRQuery]
        && ![queryType isEqualToString:EZActionTypePasteboardOCR]
        && ![queryType isEqualToString:EZActionTypeScreenshotOCR]) {
        [self.detectManager cancelOCR];
        [self.queryView startLoadingAnimation:NO];
        self.queryModel.ocrImage = nil;
        [self.queryView resetFormulaPreview];
    }
    // The text update can synchronously notify the query view's input handler.
    self.queryModel.actionType = queryType;
    [self.queryView.textView updateTextAndParagraphStyle:text];

    if (text) {
        // Updating query text programmatically loses input focus, we need to recover it.
        [self focusInputTextView];
    }
}

- (void)updateActionType:(EZActionType)actionType {
    self.queryModel.actionType = actionType;
}

- (void)scrollToEndOfTextView {
    [self.queryView scrollToEndOfTextView];
}

- (void)receiveTitlebarAction:(EZTitlebarQuickAction)action {
    NSString *inputText = self.inputText;
    NSString *transformedText;
    switch (action) {
        case EZTitlebarQuickActionWordsSegmentation:
            transformedText = [inputText segmentWords];
            break;
        case EZTitlebarQuickActionRemoveCommentBlockSymbols:
            transformedText = [inputText removeCommentBlockSymbols];
            break;
        case EZTitlebarQuickActionReplaceNewlineWithSpace:
            transformedText = [inputText replacingNewlinesWithWhitespace];
            break;
        default:
            return;
    }

    // The setter updates the model before the text view can report the edit.
    if (![inputText isEqualToString:transformedText]) {
        [self leaveDisplayedQueryHistoryEntry];
    }
    self.inputText = transformedText;
}

#pragma mark - Query History

- (BOOL)canNavigateToPreviousQuery {
    return MyConfiguration.shared.enableQueryRecords
        && (self.queryHistoryIndex > 0 || self.queryHistoryPosition == EZQueryHistoryPositionDraft);
}

- (BOOL)canNavigateToNextQuery {
    return MyConfiguration.shared.enableQueryRecords && [self nextQueryHistoryIndex] < self.queryHistory.count;
}

- (NSUInteger)nextQueryHistoryIndex {
    return self.queryHistoryIndex + (self.queryHistoryPosition == EZQueryHistoryPositionGap ? 0 : 1);
}

- (BOOL)showPreviousQuery {
    if (!self.canNavigateToPreviousQuery) {
        return NO;
    }
    NSUInteger index = self.queryHistoryIndex;
    if (self.queryHistoryPosition != EZQueryHistoryPositionDraft) {
        index--;
    }
    [self showQueryHistoryEntryAtIndex:index];
    return YES;
}

- (BOOL)showNextQuery {
    if (!self.canNavigateToNextQuery) {
        return NO;
    }
    [self showQueryHistoryEntryAtIndex:[self nextQueryHistoryIndex]];
    return YES;
}

- (void)moveQueryHistoryToEnd {
    self.queryHistoryPosition = EZQueryHistoryPositionGap;
    self.queryHistoryIndex = self.queryHistory.count;
    [self.baseQueryWindow.titleBar updateHistoryNavigationButtons];
}

- (void)clearQueryHistory:(NSNotification *)notification {
    dispatch_block_on_main_safely(^{
        [self.queryHistory removeAllObjects];
        [self moveQueryHistoryToEnd];
    });
}

- (void)queryHistoryPreferenceChanged:(NSNotification *)notification {
    [self moveQueryHistoryToEnd];
}

- (void)removeQueryHistoryRecord:(NSNotification *)notification {
    NSString *queryText = notification.userInfo[UserInfoKey.queryText];
    dispatch_block_on_main_safely(^{
        // The saved history deduplicates by normalized text, even when the window has multiple language pairs.
        NSIndexSet *removed = [self.queryHistory indexesOfObjectsPassingTest:^BOOL(EZQueryHistoryEntry *entry, NSUInteger index, BOOL *stop) {
            return [entry matchesQueryText:queryText];
        }];
        if (removed.count == 0) {
            return;
        }

        NSUInteger index = self.queryHistoryIndex;
        [self.queryHistory removeObjectsAtIndexes:removed];
        if ([removed containsIndex:index]) {
            self.queryHistoryPosition = EZQueryHistoryPositionGap;
        }
        self.queryHistoryIndex -= [removed countOfIndexesInRange:NSMakeRange(0, index)];
        [self.baseQueryWindow.titleBar updateHistoryNavigationButtons];
    });
}

- (void)leaveDisplayedQueryHistoryEntry {
    if (self.queryHistoryPosition == EZQueryHistoryPositionEntry) {
        // While a replacement is pending, Previous can recall the entry being replaced.
        self.queryHistoryPosition = EZQueryHistoryPositionDraft;
        [self.baseQueryWindow.titleBar updateHistoryNavigationButtons];
    }
}

- (nullable EZQueryHistoryEntry *)currentQueryHistoryEntry {
    return MyConfiguration.shared.enableQueryRecords && self.queryHistoryPosition != EZQueryHistoryPositionGap
        ? self.queryHistory[self.queryHistoryIndex] : nil;
}

- (void)recordQueryHistoryForModel:(EZQueryModel *)model {
    NSUInteger count = self.queryHistory.count;
    NSUInteger firstForwardIndex = [self nextQueryHistoryIndex];
    if (firstForwardIndex < count) {
        [self.queryHistory removeObjectsInRange:NSMakeRange(firstForwardIndex, count - firstForwardIndex)];
    }
    if (![self.queryHistory.lastObject refreshInputIfMatching:model]) {
        [self.queryHistory addObject:[[EZQueryHistoryEntry alloc] initWithQueryModel:model]];
        if (self.queryHistory.count > EZQueryHistoryLimit) {
            [self.queryHistory removeObjectAtIndex:0];
        }
    }
    self.queryHistoryIndex = self.queryHistory.count - 1;
    self.queryHistoryPosition = EZQueryHistoryPositionEntry;
    [self.baseQueryWindow.titleBar updateHistoryNavigationButtons];
}

- (void)showQueryHistoryEntryAtIndex:(NSUInteger)index {
    [self cancelAutoQuery];
    [self cancelDelayDetectQueryText];
    [self.detectManager cancelOCR];
    [self.queryModel stopAllService];
    [self.audioPlayer stop];
    [self.queryView startLoadingAnimation:NO];
    [self resetResultGrowth];

    EZQueryHistoryEntry *entry = self.queryHistory[index];
    EZQueryModel *model = [entry makeQueryModel];
    model.queryViewHeight = self.queryModel.queryViewHeight;
    self.queryHistoryIndex = index;
    self.queryHistoryPosition = EZQueryHistoryPositionEntry;
    self.queryView.isTypingChinese = NO;
    [self resetAllResults];
    [self bindQueryModel:model];

    EZQueryService *restoredPrimaryService = nil;
    EZQueryService *restoredTextService = nil;
    EZQueryService *restoredHTMLService = nil;
    NSMutableArray<EZQueryResult *> *results = [NSMutableArray arrayWithCapacity:self.services.count];
    for (EZQueryService *service in self.services) {
        NSString *serviceIdentifier = service.serviceTypeWithUniqueIdentifier;
        EZQueryResult *result = [entry resultForService:serviceIdentifier];
        BOOL canRestore = result && [result canRestoreForService:service];
        service.historyCardEnablesQuery = canRestore && result.isShowing;
        if (canRestore) {
            service.result = result;
            BOOL hasText = [result.copiedText ns_trim].length > 0 || [result.translatedText ns_trim].length > 0;
            // A collapsed HTML card will not render to produce copyable text.
            BOOL canRenderHTML = result.isShowing && result.htmlString.length > 0;
            if ((hasText || canRenderHTML) && [serviceIdentifier isEqualToString:entry.firstServiceIdentifier]) {
                restoredPrimaryService = service;
            }
            if (hasText) {
                restoredTextService = restoredTextService ?: service;
            } else if (canRenderHTML && !restoredHTMLService) {
                restoredHTMLService = service;
            }
        }
        [results addObject:service.result];
    }
    self.firstService = restoredPrimaryService ?: restoredTextService ?: restoredHTMLService;
    self.inputText = model.inputText;
    [self cancelAutoQuery];
    [self cancelDelayDetectQueryText];
    [self updateCellWithResults:results reloadData:YES];
    [self.scrollView.contentView scrollToPoint:NSZeroPoint];
    [self.scrollView reflectScrolledClipView:self.scrollView.contentView];
    [self.baseQueryWindow.titleBar updateHistoryNavigationButtons];
}

#pragma mark - Query Methods

- (void)startQueryWithType:(EZActionType)actionType historySession:(nullable NSObject *)historySession {
    NSImage *ocrImage = self.queryModel.ocrImage;

    if (ocrImage && ([actionType isEqualToString:EZActionTypeOCRQuery]
                     || [actionType isEqualToString:EZActionTypePasteboardOCR])) {
        // This path is an explicit retry, independent of initial-capture preferences.
        [self startOCRImage:ocrImage actionType:actionType autoQuery:YES captureScreen:nil
               capturePoint:CGPointZero historySession:historySession];
    } else {
        [self startQueryText:self.inputText actionType:actionType continuingOCR:NO historySession:historySession];
    }
}

/// Directly query model.
- (void)queryCurrentModelWithHistorySession:(nullable NSObject *)historySession {
    if (self.queryText.length == 0) {
        MMLogWarn(@"query text is empty");
        return;
    }


    [self leaveDisplayedQueryHistoryEntry];
    // !!!: Reset all result before new query.
    [self resetAllResults];

    if (self.queryModel.needDetectLanguage) {
        [self detectQueryText:^(NSString *_Nonnull language) {
            [self queryAllSerives:self.queryModel excludingService:nil historySession:historySession];
        }];
    } else {
        [self queryAllSerives:self.queryModel excludingService:nil historySession:historySession];
    }
}

/// The combined image request already owns the excluded service's translation.
- (void)queryAllSerives:(EZQueryModel *)queryModel
      excludingService:(nullable EZQueryService *)excludedService
        historySession:(nullable NSObject *)historySession {
    if (queryModel.queryText.length == 0) {
        return;
    }

    MMLogInfo(@"query: %@ --> %@", queryModel.queryFromLanguage, queryModel.queryTargetLanguage);
    if (EZCanRecordQueryHistory(historySession)) {
        [self recordQueryHistoryForModel:queryModel];
        [QueryRecordManager.shared addRecordWithQueryText:queryModel.queryText
                                             fromLanguage:queryModel.queryFromLanguage
                                               toLanguage:queryModel.queryTargetLanguage
                                                       to:RecordTypeHistory];
    }

    self.firstService = nil;
    for (EZQueryService *service in self.services) {
        BOOL isCombinedService = service == excludedService;
        BOOL enableAutoQuery = (service.isQueryEnabled || isCombinedService)
            && service.enabledAutoQuery && service.supportedQueryType != EZQueryTextTypeNone;
        BOOL expandedDuringOCR = excludedService && !isCombinedService && service.isQueryEnabled
            && service.result.isShowing && service.result.manualShow && !service.result.hasShowingResult;
        if (!enableAutoQuery) {
            if (expandedDuringOCR) {
                [self queryWithModel:queryModel service:service historySession:historySession];
                continue;
            }
            MMLogInfo(@"service disabled: %@", service.serviceTypeWithUniqueIdentifier);
            continue;
        }

        if (isCombinedService) {
            [EZLocalStorage.shared increaseQueryService:service];
        } else {
            [self queryWithModel:queryModel service:service historySession:historySession];
        }

        if (!self.firstService) {
            self.firstService = service;
            [self autoCopyTranslatedTextOfService:service];
        }
    }
    if (EZCanRecordQueryHistory(historySession)) {
        [self currentQueryHistoryEntry].firstServiceIdentifier = self.firstService.serviceTypeWithUniqueIdentifier;
    }

    [[EZLocalStorage shared] increaseQueryCount:self.inputText];

    // Auto play query text if it is an English word.
    [self autoPlayEnglishWordAudio];
}

- (void)queryWithModel:(EZQueryModel *)queryModel
               service:(EZQueryService *)service
        historySession:(nullable NSObject *)historySession {
    if (!service.isQueryEnabled) {
        MMLogWarn(@"service disabled: %@", service.serviceTypeWithUniqueIdentifier);
        return;
    }
    if (queryModel.queryText.length == 0) {
        MMLogWarn(@"queryText is empty");
        return;
    }

    EZQueryHistoryEntry *entry = nil;
    if (EZCanRecordQueryHistory(historySession)) {
        entry = [self currentQueryHistoryEntry];
        if (self.queryHistoryPosition != EZQueryHistoryPositionEntry || ![entry matches:queryModel]) {
            // A manually opened result card can start a translation without running the full query.
            [self recordQueryHistoryForModel:queryModel];
            entry = [self currentQueryHistoryEntry];
            entry.firstServiceIdentifier = service.serviceTypeWithUniqueIdentifier;
        }
    }

    EZQueryResult *result = service.result;
    result.isShowing = YES;
    result.isLoading = YES;
    [self updateResultLoadingAnimation:result];

    NSString *queryText = [queryModel.queryText copy];
    EZResultGrowth growth = service.deliversIncrementalTextResults ? EZResultGrowthIncremental : EZResultGrowthBatch;
    __weak EZQueryHistoryEntry *historyEntry = entry;
    [service startQueryStream:queryModel completionHandler:^(EZQueryResult *result, NSError *_Nullable error) {
        [self handleQueryResult:result error:error model:queryModel service:service
                      queryText:queryText historySession:historySession growth:growth historyEntry:historyEntry];
    }];

    [EZLocalStorage.shared increaseQueryService:service];
}

/// Keep history, audio, copy and dictionary handling identical for image and text translations.
- (void)handleQueryResult:(EZQueryResult *)result
                    error:(NSError *)error
                    model:(EZQueryModel *)queryModel
                  service:(EZQueryService *)service
                queryText:(NSString *)queryText
           historySession:(nullable NSObject *)historySession
                   growth:(EZResultGrowth)growth
             historyEntry:(nullable EZQueryHistoryEntry *)historyEntry {
    if (error) {
        MMLogError(@"service: %@, query error code: %ld", service.serviceType, (long)error.code);
    }
    result.error = [EZQueryError queryErrorFrom:error];

    // Auto convert to traditional Chinese if needed.
    if (service.autoConvertTraditionalChinese &&
        [self.queryModel.queryTargetLanguage isEqualToString:EZLanguageTraditionalChinese]) {
        [service.result convertToTraditionalChineseResult];
    }

    BOOL hideResult = !result.manualShow && !result.hasTranslatedResult && result.isWarningErrorType;
    if (hideResult) {
        result.isShowing = NO;
    }

    if (historyEntry && EZCanRecordQueryHistory(historySession)
        && [self serviceWithType:result.serviceTypeWithUniqueIdentifier] == service) {
        if (result.isStreamFinished) {
            [historyEntry storeResult:result];
        } else if (!result.didStopBlock) {
            // The card can still be stopped after the user edits or translates different input.
            __weak EZQueryHistoryEntry *entry = historyEntry;
            result.didStopBlock = ^(EZQueryResult *stoppedResult) {
                if (EZCanRecordQueryHistory(historySession)) {
                    [entry storeResult:stoppedResult];
                }
            };
        }
    }

    //        MMLogInfo(@"update service: %@, %@", service.serviceType, result);
    [self updateCellWithResult:result reloadData:YES growth:growth];

    if (service == self.firstService) {
        BOOL shouldRecord = !service.isStream || result.isStreamFinished;
        if (EZCanRecordQueryHistory(historySession) && shouldRecord && result.error == nil
            && result.translatedText.length && queryText.length) {
            [QueryRecordManager.shared updateTranslatedResult:result.translatedText
                                                  forQueryText:queryText
                                                            in:RecordTypeHistory];
        }
        // Append the query to the vocabulary notebook when it has content.
        // HTML-only dictionary results (Apple Dictionary, MDict) carry neither a
        // word result nor translated text, so htmlString must count as content too.
        BOOL hasContent = queryText.length > 0
            && (result.wordResult != nil
                || result.translatedText.length > 0
                || result.htmlString.length > 0);
        if (shouldRecord && hasContent && result.error == nil) {
            [VocabularyNotebookService.shared appendWithQueryModel:queryModel result:result];
        }
    }

    if (service.autoCopyTranslatedTextBlock && !result.isCombinedOCRFailure) {
        BOOL shouldAutoCopy = !service.isStream || result.isStreamFinished;
        if (shouldAutoCopy) {
            service.autoCopyTranslatedTextBlock(result, error);
        }
    }
}

- (void)updateResultLoadingAnimation:(EZQueryResult *)result {
    EZResultView *resultView = [self resultCellOfResult:result];
    [resultView updateLoadingAnimation];
}

#pragma mark - NSTableViewDataSource

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return self.services.count + [self resultCellOffset];
}

#pragma mark - NSTableViewDelegate

// View-base 设置某个元素的具体视图
- (nullable NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(nullable NSTableColumn *)tableColumn row:(NSInteger)row {
    //    MMLogInfo(@"tableView for row: %ld", row);

    if ([self isInputFieldCellAtRow:row]) {
        self.queryView = [self createQueryView];
        self.queryView.associatedWindowType = self.windowType;
        [self.queryView initializeAimatedButtonAlphaValue:self.queryModel];
        self.queryView.queryModel = self.queryModel;
        return self.queryView;
    }

    if ([self isSelectLanguageCellAtRow:row]) {
        EZSelectLanguageCell *selectLanguageCell = [self.tableView makeViewWithIdentifier:EZSelectLanguageCellId owner:self];
        if (!selectLanguageCell) {
            selectLanguageCell = [[EZSelectLanguageCell alloc] initWithFrame:[self tableViewContentBounds]];
            selectLanguageCell.identifier = EZSelectLanguageCellId;
        }
        selectLanguageCell.queryModel = self.queryModel;
        self.selectLanguageCell = selectLanguageCell;

        mm_weakify(self);
        [selectLanguageCell setEnterActionBlock:^(EZLanguage from, EZLanguage to) {
            mm_strongify(self);
            self.queryModel.userSourceLanguage = from;
            self.queryModel.userTargetLanguage = to;

            [self retryQueryWithLanguage:EZLanguageAuto];
        }];
        [selectLanguageCell setToggleTranslationLanguagesBlock:^{
            mm_strongify(self);
            [self toggleTranslationLanguages];
        }];
        return selectLanguageCell;
    }

    EZResultView *resultCell = [self resultCellAtRow:row];
    resultCell.associatedWindowType = self.windowType;

    return resultCell;
}

- (NSTableRowView *)tableView:(NSTableView *)tableView rowViewForRow:(NSInteger)row {
    return [[EZTableRowView alloc] init];
}

- (CGFloat)tableView:(NSTableView *)tableView heightOfRow:(NSInteger)row {
    CGFloat height;

    if ([self isInputFieldCellAtRow:row]) {
        CGFloat queryViewHeight = self.queryModel.queryViewHeight;
        CGFloat minimumHeight = [self miniQueryViewHeight];
        height = isfinite(queryViewHeight) ? MAX(queryViewHeight, minimumHeight) : minimumHeight;
    } else if ([self isSelectLanguageCellAtRow:row]) {
        height = 35;
    } else {
        EZQueryResult *result = [self serviceAtRow:row].result;
        if (result.isShowing) {
            // A non-zero value must be set, but the initial viewHeight is 0.
            height = MAX(result.viewHeight, EZResultViewMiniHeight);
        } else {
            height = EZResultViewMiniHeight;
        }
    }
    //    MMLogInfo(@"row: %ld, height: %@", row, @(height));

    return height;
}

// Disable select cell
- (BOOL)tableView:(NSTableView *)tableView shouldSelectRow:(NSInteger)row {
    return NO;
}


#pragma mark - Update TableView and row cell.

/// Reset tableView, reloadData
- (void)resetTableView:(nullable void (^)(void))completion {
    [self resetQueryAndResults];
    [self reloadTableViewDataWithoutWindowHeightUpdate:^{
        // Callers position the window by its height, so fit it now instead of coalescing the update.
        [self applyWindowHeightAnimated:NO];
        if (completion) {
            completion();
        }
    }];
}

/// TableView reloadData, and update window height.
- (void)reloadTableViewData:(nullable void (^)(void))completion {
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        [self updateWindowHeight];
        if (completion) {
            completion();
        }
    }];

    [self.tableView reloadData];
    [CATransaction commit];
}

/// Reload table view only. Caller is responsible for window height updates.
- (void)reloadTableViewDataWithoutWindowHeightUpdate:(nullable void (^)(void))completion {
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        if (completion) {
            completion();
        }
    }];

    [self.tableView reloadData];
    [CATransaction commit];
}

- (void)closeAllResultView:(void (^)(void))completionHandler {
    [self.queryModel stopAllService];

    // !!!: Need to update all result cells, even it's not showing, it may show error image.
    NSArray *allResults = [self resetAllResults];
    [self updateCellWithResults:allResults reloadData:YES completionHandler:completionHandler];
}


- (void)updateCellWithResult:(EZQueryResult *)result reloadData:(BOOL)reloadData {
    [self updateCellWithResult:result reloadData:reloadData growth:EZResultGrowthBatch];
}

- (void)updateCellWithResult:(EZQueryResult *)result reloadData:(BOOL)reloadData growth:(EZResultGrowth)growth {
    if (result) {
        [self updateCellWithResults:@[ result ] reloadData:reloadData growth:growth completionHandler:nil];
    }
}

- (void)updateCellWithResult:(EZQueryResult *)result reloadData:(BOOL)reloadData completionHandler:(void (^)(void))completionHandler {
    [self updateCellWithResults:@[ result ] reloadData:reloadData completionHandler:completionHandler];
}

- (void)updateCellWithResults:(NSArray<EZQueryResult *> *)results reloadData:(BOOL)reloadData {
    [self updateCellWithResults:results reloadData:reloadData completionHandler:nil];
}

- (void)updateCellWithResults:(NSArray<EZQueryResult *> *)results reloadData:(BOOL)reloadData completionHandler:(void (^)(void))completionHandler {
    [self updateCellWithResults:results reloadData:reloadData growth:EZResultGrowthNone completionHandler:completionHandler];
}

- (void)updateCellWithResults:(NSArray<EZQueryResult *> *)results
                  reloadData:(BOOL)reloadData
                      growth:(EZResultGrowth)growth
           completionHandler:(void (^)(void))completionHandler {
    NSMutableIndexSet *rowIndexes = [NSMutableIndexSet indexSet];
    for (EZQueryResult *result in results) {
        // !!!: Render webView html takes a little time(~0.5s), so we stop loading when webView finished loading.
        BOOL isFinished = YES;
        if (result.isShowing && result.htmlString.length) {
            isFinished = result.webViewManager.wordResultViewHeight > 0;
        }
        if (!result.isCombinedOCRInProgress) {
            result.isLoading = !isFinished;
        }

        NSIndexSet *indexSet = [self indexSetOfResult:result];
        if (indexSet) {
            [rowIndexes addIndexes:indexSet];
        }
    }
    [self updateTableViewRowIndexes:rowIndexes reloadData:reloadData growth:growth completionHandler:completionHandler];
}

- (void)updateTableViewRowIndexes:(NSIndexSet *)rowIndexes reloadData:(BOOL)reloadData {
    [self updateTableViewRowIndexes:rowIndexes reloadData:reloadData growth:EZResultGrowthNone completionHandler:nil];
}

/// Commit row layout immediately; only the enclosing window animates.
- (void)updateTableViewRowIndexes:(NSIndexSet *)rowIndexes
                       reloadData:(BOOL)reloadData
                           growth:(EZResultGrowth)growth
                completionHandler:(void (^)(void))completionHandler {
    dispatch_block_on_main_safely(^{
        if (reloadData) {
            // !!!: Note: For NSView-based table views, this method drops the view-cells in the table row, but not the NSTableRowView instances.

            // ???: need to check.

            [self.tableView reloadDataForRowIndexes:rowIndexes columnIndexes:[NSIndexSet indexSetWithIndex:0]];
        }

        if (growth != EZResultGrowthNone && self.baseQueryWindow.resultGrowthAnchor) {
            // Results below the viewport still have to be measured before they can move the window.
            [rowIndexes enumerateIndexesUsingBlock:^(NSUInteger row, BOOL *stop) {
                if (row < self.tableView.numberOfRows && [self serviceAtRow:row].result.isShowing) {
                    [self.tableView viewAtColumn:0 row:row makeIfNecessary:YES];
                }
            }];
        }
        if ([self updateRowHeightsWithoutAnimation:rowIndexes]) {
            self.pendingResultGrowth = MAX(self.pendingResultGrowth, growth);
        }
        [self updateWindowHeight];
        if (completionHandler) {
            completionHandler();
        }
    });
}

- (BOOL)updateRowHeightsWithoutAnimation:(NSIndexSet *)rowIndexes {
    if (self.isUpdatingRowHeights) {
        return NO;
    }
    self.isUpdatingRowHeights = YES;
    NSMutableIndexSet *changedRows = [NSMutableIndexSet indexSet];
    __block BOOL grew = NO;
    [rowIndexes enumerateIndexesUsingBlock:^(NSUInteger row, BOOL *stop) {
        if (row >= self.tableView.numberOfRows) {
            return;
        }
        CGFloat height = [self tableView:self.tableView heightOfRow:row] + self.tableView.intercellSpacing.height;
        CGFloat heightChange = height - [self.tableView rectOfRow:row].size.height;
        if (fabs(heightChange) >= EZLayoutGeometryTolerance_0_5) {
            [changedRows addIndex:row];
            grew |= heightChange > 0;
        }
    }];
    if (changedRows.count) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = 0;
            [self.tableView noteHeightOfRowsWithIndexesChanged:changedRows];
        } completionHandler:nil];
    }
    self.isUpdatingRowHeights = NO;
    return grew;
}

- (void)updateQueryCell {
    [self updateQueryCellWithCompletionHandler:nil];
}

/// Update query cell data and row height.
- (void)updateQueryCellWithCompletionHandler:(nullable void (^)(void))completionHandler {
    if (self.isInputFieldCellVisible) {
        NSIndexSet *firstIndexSet = [NSIndexSet indexSetWithIndex:self.inputFieldCellIndex];
        [self updateTableViewRowIndexes:firstIndexSet reloadData:NO growth:self.inputResultGrowth completionHandler:completionHandler];
    }
}

- (void)updateSelectLanguageCell {
    if (self.isSelectLanguageCellVisible) {
        NSIndexSet *rowIndexes = [NSMutableIndexSet indexSetWithIndex:self.selectLanguageCellIndex];
        [self.tableView reloadDataForRowIndexes:rowIndexes columnIndexes:[NSIndexSet indexSetWithIndex:0]];
    }
}


// iterate all result cell, if cell height is not equal to the result cell height, update cell height.
- (void)updateAllResultCellHeightIfNeed {
    NSInteger offset = [self resultCellOffset];
    NSInteger numberOfRows = [self.tableView numberOfRows];
    for (NSInteger row = offset; row < numberOfRows; row++) {
        EZQueryService *service = [self serviceAtRow:row];
        EZQueryResult *result = service.result;
        if (result) {
            EZResultView *resultCell = [[[self.tableView rowViewAtRow:row makeIfNecessary:NO] subviews] firstObject];
            CGFloat cellHeight = resultCell.height;
            CGFloat resultHeight = result.viewHeight;
            if (cellHeight != resultHeight) {
                [self updateResultCellHeight:result];
            }
        }
    }
}

- (void)updateTableViewHeight {
    NSIndexSet *indexSet = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, [self.tableView numberOfRows])];
    [self updateRowHeightsWithoutAnimation:indexSet];
}

- (void)updateResultCellHeight:(EZQueryResult *)result {
    NSIndexSet *indexSet = [self indexSetOfResult:result];
    if (indexSet) {
        [self updateRowHeightsWithoutAnimation:indexSet];
    }
}

- (nullable NSIndexSet *)indexSetOfResult:(EZQueryResult *)result {
    NSInteger row = [self rowIndexOfResult:result];
    if (row == NSNotFound) {
        return nil;
    }
    NSInteger index = row + [self resultCellOffset];
    return [NSIndexSet indexSetWithIndex:index];
}

/// !!!: Maybe return NSNotFound
- (NSUInteger)rowIndexOfResult:(EZQueryResult *)result {
    NSString *serviceTypeWithUniqueIdentifier = result.serviceTypeWithUniqueIdentifier;
    // Sometimes the query is very slow, and at that time the user may have turned off the service in the settings page.
    NSInteger row = [self.serviceTypeIds indexOfObject:serviceTypeWithUniqueIdentifier];
    return row;
}


- (void)resetCellWithService:(EZQueryService *)service
                   autoQuery:(BOOL)autoQuery
              historySession:(nullable NSObject *)historySession {
    [self resetService:service];

    EZQueryResult *newResult = [service resetServiceResult];

    [self updateCellWithResult:newResult reloadData:YES completionHandler:^{
        if (autoQuery) {
            // Make enabledQuery = YES before retry, it may be closed manually.
            service.enabledQuery = YES;

            [self queryWithModel:self.queryModel service:service historySession:historySession];
        }
    }];
}

- (void)resetService:(EZQueryService *)service {
    // We need to set service.queryModel first, otherwise result.queryModel will be nil.
    service.queryModel = self.queryModel;
    [service resetServiceResult];
    service.windowType = self.windowType;
}

- (void)updateService:(NSString *)serviceTypeWithUniqueIdentifier autoQuery:(BOOL)autoQuery {
    NSMutableArray *newServices = [self.services mutableCopy];
    for (EZQueryService *service in self.services) {
        if ([service.serviceTypeWithUniqueIdentifier isEqualToString:serviceTypeWithUniqueIdentifier]) {
            if (!autoQuery) {
                [self updateCellWithResult:service.result reloadData:YES completionHandler:nil];
                return;
            }

            EZQueryService *updatedService = [EZLocalStorage.shared service:serviceTypeWithUniqueIdentifier windowType:self.windowType];
            if (!updatedService) {
                return;
            }

            // Stop any active stream before discarding the old service so stale
            // updates cannot leak after configuration changes replace the instance.
            [self.queryModel stopServiceRequest:service.serviceTypeWithUniqueIdentifier];

            // For some strange reason, the old service can not be deallocated, this will cause a memory leak, and we also need to cancel old services subscribers.
            if ([service isKindOfClass:EZStreamService.class]) {
                [((EZStreamService *)service) cancelSubscribers];
            }

            NSInteger index = [self.serviceTypeIds indexOfObject:serviceTypeWithUniqueIdentifier];
            newServices[index] = updatedService;
            self.services = newServices.copy;

            [self resetCellWithService:updatedService autoQuery:autoQuery historySession:MyConfiguration.shared.queryHistorySession];

            return;
        }
    }
}

- (void)resetAllCellWithServices:(NSArray *)allServices completion:(void (^)(void))completion {
    [self setupServices:allServices];
    [self reloadTableViewData:completion];
}

/// Get latest services from local storage.
- (NSArray<EZQueryService *> *)latestServices {
    return [EZLocalStorage.shared enabledServices:self.windowType];
}


#pragma mark - Update Data.

- (void)clearHistoryCardQueryEnablement {
    for (EZQueryService *service in self.services) {
        service.historyCardEnablesQuery = NO;
    }
}

- (void)resetQueryAndResults {
    [self resetResultGrowth];
    [self.detectManager cancelOCR];
    [self.queryView startLoadingAnimation:NO];
    [self clearHistoryCardQueryEnablement];
    [self resetAllResults];

    if (self.inputText.length || self.queryModel.ocrImage) {
        self.queryModel.ocrImage = nil;
        self.inputText = @"";
    }
    [self moveQueryHistoryToEnd];
}

- (void)resetResultGrowth {
    self.pendingResultGrowth = EZResultGrowthNone;
    self.streamingGrowthStage = QueryWindowStreamingStageInitial;
}

- (NSArray<EZQueryResult *> *)resetAllResults {
    NSMutableArray *allResults = [NSMutableArray array];
    for (EZQueryService *service in self.services) {
        EZQueryResult *result = [service resetServiceResult];
        [allResults addObject:result];
    }
    return allResults;
}

- (void)discardDictionaryWebViews {
    for (EZQueryService *service in self.services) {
        EZQueryResult *result = service.result;
        if (!EZResultNeedsDictionaryHTMLHeight(result)) {
            continue;
        }

        EZResultView *resultCell = [self resultCellOfResult:result];
        [resultCell.wordResultView.webView removeFromSuperview];
        resultCell.wordResultView.webView = nil;
        [result.webViewManager discardReusableWebView];
    }
}

- (nullable EZResultView *)resultCellOfResult:(EZQueryResult *)result {
    NSInteger index = [self.serviceTypeIds indexOfObject:result.serviceTypeWithUniqueIdentifier];
    if (index != NSNotFound) {
        NSInteger row = index + [self resultCellOffset];
        EZResultView *resultCell = [[[self.tableView rowViewAtRow:row makeIfNecessary:NO] subviews] firstObject];

        // ???: Why is it possible to return a EZSelectLanguageCell ?
        if ([resultCell isKindOfClass:[EZResultView class]]) {
            return resultCell;
        }
    }

    return nil;
}

- (void)updateResultCell:(EZQueryResult *)result {
    EZResultView *resultView = [self resultCellOfResult:result];
    resultView.result = result;
}

- (void)delayDetectQueryText {
    [self cancelDelayDetectQueryText];
    [self performSelector:@selector(detectQueryText:) withObject:nil afterDelay:EZDelayDetectTextLanguageInterval];
}

- (void)cancelDelayDetectQueryText {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(detectQueryText:) object:nil];
}

/// Detect query text, and update select language cell.
- (void)detectQueryText:(nullable void (^)(NSString *language))completion {
    [self cancelDelayDetectQueryText];

    NSString *queryText = self.queryText ?: @"";
    EZQueryModel *activeModel = self.queryModel;
    [self.detectManager detectText:queryText completion:^(EZQueryModel *queryModel, NSError *error) {
        // Language detection is async, so ignore callbacks for an older query.
        NSString *currentQueryText = self.queryText ?: @"";
        if (self.queryModel != activeModel || ![currentQueryText isEqualToString:queryText]) {
            return;
        }
        // `self.queryModel.detectedLanguage` has already been updated inside the method.

        // Show detected language button if has queryText, even detect language is auto.
        BOOL showAutoLanguage = YES;
        if (self.queryText.length == 0) {
            showAutoLanguage = NO;
        }
        self.queryModel.showAutoLanguage = showAutoLanguage;

        [self updateQueryViewModelAndDetectedLanguage:queryModel];

        if (completion) {
            completion(queryModel.detectedLanguage);
        }
    }];
}

- (void)updateQueryViewModelAndDetectedLanguage:(EZQueryModel *)queryModel {
    self.queryView.clearButtonHidden = queryModel.inputText.length == 0
        && [self allShowingResults].count == 0;

    self.queryView.queryModel = queryModel;
    [self updateQueryCell];
    [self updateSelectLanguageCell];
}


// TODO: need to check, use true cell result, rather than self result
- (NSArray *)allShowingResults {
    NSMutableArray *results = [NSMutableArray array];
    for (EZQueryService *service in self.services) {
        EZQueryResult *result = service.result;
        if (result.isShowing) {
            [results addObject:result];
        }
    }

    return results;
}

/// Just set result isShowing to NO, not update cell view.
- (void)closeAllShowingResults {
    NSArray *results = [self allShowingResults];
    for (EZQueryResult *result in results) {
        result.isShowing = NO;
        result.isLoading = NO;
    }
}

/// Set all result webViewManager.isLoad to NO
- (void)setNeedUpdateIframeHeightForAllResults {
    for (EZQueryService *service in self.services) {
        EZQueryResult *result = service.result;
        result.webViewManager.needUpdateIframeHeight = YES;
    }
}

- (void)disableReplaceTextButton {
    for (EZQueryService *service in self.services) {
        service.result.showReplaceButton = NO;

        EZResultView *resultView = [self resultCellOfResult:service.result];
        resultView.wordResultView.replaceTextButton.enabled = NO;
    }
}


#pragma mark - Set up cell view

- (EZQueryView *)createQueryView {
    EZQueryView *queryView = [self.tableView makeViewWithIdentifier:EZQueryViewId owner:self];
    if (!queryView) {
        queryView = [[EZQueryView alloc] initWithFrame:[self tableViewContentBounds]];
        queryView.identifier = EZQueryViewId;
    }

    // placeholder, just for new user.
    NSString *placeholderText = NSLocalizedString(@"placeholder", nil);
    if (EZLocalStorage.shared.queryCount > 100) {
        placeholderText = @"";
    }
    queryView.placeholderText = placeholderText;

    queryView.audioButton.audioPlayer = self.audioPlayer;

    mm_weakify(self);
    [queryView setUpdateInputTextBlock:^(NSString *text, CGFloat queryViewHeight) {
        mm_strongify(self);
        //        MMLogInfo(@"UpdateQueryTextBlock");

        // !!!: The code here is a bit messy, so you need to be careful about changing it.

        // But, since there are cases where the query text is set manually, such as query selected text, where the query text is set first and then the input text is modified, the query cell must be updated for such cases.

        if ([self.queryModel.actionType isEqualToString:EZActionTypeInputQuery]) {
            [self.detectManager cancelOCR];
        }

        // Reduce the update frequency, update only when the queryText or height changes.
        NSString *oldInputText = self.inputText;
        BOOL inputChanged = ![oldInputText isEqualToString:text];
        if (!inputChanged && self.queryModel.queryViewHeight == queryViewHeight) {
            return;
        }

        // History restoration updates inputText before the view sends this callback.
        if (inputChanged) {
            [self leaveDisplayedQueryHistoryEntry];
        }
        self.inputText = text;

        // Only detect when query text is changed.
        if (![[self.inputText  ns_trim] isEqualToString:[oldInputText  ns_trim]]) {
            [self delayDetectQueryText];
        }

        self.queryModel.queryViewHeight = queryViewHeight;
        [self updateQueryCell];
    }];

    [queryView setEnterActionBlock:^(NSString *text) {
        mm_strongify(self);
        [self startQueryText:text];
    }];

    [queryView setPasteTextBlock:^(NSString *_Nonnull text) {
        mm_strongify(self);
        BOOL autoQuery = [MyConfiguration.shared autoQueryPastedText];
        if (autoQuery) {
            [self startQueryText:text];
        }
    }];

    [queryView setPlayAudioBlock:^(NSString *text) {
        mm_strongify(self);
        [self togglePlayQueryText];
    }];

    [queryView setCopyTextBlock:^(NSString *text) {
        [text ns_copyAndShowToast:YES];
    }];

    [queryView setClearBlock:^(NSString *_Nonnull text) {
        mm_strongify(self);
        [self clearAll];
    }];

    [queryView setSelectedLanguageBlock:^(EZLanguage language) {
        mm_strongify(self);

        EZLanguage detectedLanguage = self.queryModel.detectedLanguage;
        if (![detectedLanguage isEqualToString:language]) {
            self.queryModel.detectedLanguage = language;
            [self retryQueryWithLanguage:language];

            [self updateSelectLanguageCell];

            NSDictionary *dict = @{
                @"autoDetect" : detectedLanguage,
                @"userSelect" : language,
            };
            [EZAnalyticsService logEventWithName:@"change_detected_language" parameters:dict];
        }
    }];

    return queryView;
}

- (EZResultView *)resultCellAtRow:(NSInteger)row {
    EZQueryService *service = [self serviceAtRow:row];
    EZResultView *resultCell = [self.tableView makeViewWithIdentifier:EZResultViewId owner:self];

    if (!resultCell) {
        resultCell = [[EZResultView alloc] initWithFrame:[self tableViewContentBounds]];
        resultCell.identifier = EZResultViewId;
    }

    EZQueryResult *result = service.result;
    resultCell.service = service;
    resultCell.result = result;
    [self setupResultCell:resultCell];

    WKWebView *webView = nil;
    if ([service.serviceType isEqualToString:EZServiceTypeAppleDictionary]) {
        EZWebViewManager *webViewManager = result.webViewManager;
        BOOL shouldRenderHTML = EZResultShouldRenderDictionaryHTML(result);
        BOOL htmlChanged = ![webViewManager.loadedHTMLString isEqualToString:result.htmlString];
        BOOL needLoadHTML = shouldRenderHTML && (!webViewManager.isLoaded || htmlChanged);
        BOOL needUpdateIframe = shouldRenderHTML && webViewManager.needUpdateIframeHeight && webViewManager.isLoaded;
        if (needLoadHTML || needUpdateIframe) {
            webView = webViewManager.webView;
            resultCell.wordResultView.webView = webView;
        }

        if (needLoadHTML) {
            NSUInteger renderGeneration = [webViewManager beginRenderingHTML];
            webViewManager.isLoaded = YES;
            webViewManager.loadedHTMLString = result.htmlString;
            WKNavigation *navigation = [webView loadHTMLString:result.htmlString baseURL:nil];
            [webViewManager trackRenderingNavigation:navigation renderGeneration:renderGeneration];
        } else if (needUpdateIframe) {
            [webViewManager updateAllIframe];
        }
    } else if ([service.serviceType isEqualToString:EZServiceTypeMDict]) {
        EZWebViewManager *webViewManager = result.webViewManager;
        BOOL shouldRenderHTML = EZResultShouldRenderDictionaryHTML(result);
        BOOL htmlChanged = ![webViewManager.loadedHTMLString isEqualToString:result.htmlString];
        BOOL needLoadHTML = shouldRenderHTML && (!webViewManager.isLoaded || htmlChanged);
        BOOL needUpdateIframe = shouldRenderHTML && webViewManager.needUpdateIframeHeight && webViewManager.isLoaded;
        if (needLoadHTML || needUpdateIframe) {
            webView = webViewManager.webView;
            webView.appearance = nil;
            resultCell.wordResultView.webView = webView;
        }

        if (needLoadHTML) {
            NSUInteger renderGeneration = [webViewManager beginRenderingHTML];
            webViewManager.isLoaded = YES;
            webViewManager.loadedHTMLString = result.htmlString;
            WKNavigation *navigation = [webView loadHTMLString:result.htmlString baseURL:nil];
            [webViewManager trackRenderingNavigation:navigation renderGeneration:renderGeneration];
        } else if (needUpdateIframe) {
            [webViewManager updateAllIframe];
        }
    }

    return resultCell;
}

/// Configure callbacks for a reusable result cell.
- (void)setupResultCell:(EZResultView *)resultView {
    EZQueryResult *result = resultView.result;
    EZQueryService *service = [self serviceWithType:result.serviceTypeWithUniqueIdentifier];
    if (!service) {
        return;
    }

    mm_weakify(self);
    [resultView setQueryTextBlock:^(NSString *_Nonnull word) {
        mm_strongify(self);
        [self startQueryText:word];
    }];

    [resultView setRetryBlock:^(EZQueryResult *result) {
        mm_strongify(self);
        NSObject *historySession = MyConfiguration.shared.queryHistorySession;
        if (result.combinedOCRRetryRequiresImage && self.queryModel.ocrImage
            && [result.queryText isEqualToString:self.queryModel.queryText]) {
            service.enabledQuery = YES;
            [self startQueryWithType:self.queryModel.actionType historySession:historySession];
            return;
        }
        [self resetCellWithService:service autoQuery:YES historySession:historySession];
    }];

    // Do not capture `result`; the block receives the current result instance.
    [resultView setClickArrowBlock:^(EZQueryResult *newResult) {
        mm_strongify(self);
        BOOL isShowing = newResult.isShowing;

        if (!isShowing) {
            [service.audioPlayer stop];
        }

        service.enabledQuery = isShowing;
        [self handleArrowToggleForResult:newResult service:service isShowing:isShowing];
    }];
}

#pragma mark - Result Arrow Toggle

/// Route an arrow toggle to refresh, query, or redraw the result cell.
- (void)handleArrowToggleForResult:(EZQueryResult *)result
                            service:(EZQueryService *)service
                          isShowing:(BOOL)isShowing {
    NSString *currentQueryText = self.queryModel.queryText ?: @"";
    NSString *resultQueryText = result.queryText ?: @"";
    NSObject *historySession = MyConfiguration.shared.queryHistorySession;
    BOOL canQueryExpandedResult = isShowing && !self.detectManager.isAwaitingCombinedOCRSource
        && !result.isCombinedOCRInProgress;

    // Expanded cells can still hold rendered content from an older query.
    BOOL hasStaleExpandedResult = canQueryExpandedResult && result.hasShowingResult
        && ![resultQueryText isEqualToString:currentQueryText];

    if (hasStaleExpandedResult) {
        [self performAfterLanguageDetectionIfNeeded:^{
            [self requeryStaleExpandedResultIfToggleStillValid:result
                                                       service:service
                                                     queryText:currentQueryText
                                                historySession:historySession];
        }];
        return;
    }

    // Newly expanded services with no visible result should query this text.
    BOOL needsQueryForExpandedService = canQueryExpandedResult && !result.hasShowingResult;
    if (needsQueryForExpandedService) {
        [self performAfterLanguageDetectionIfNeeded:^{
            [self queryExpandedServiceIfToggleStillValid:service
                                                  result:result
                                               queryText:currentQueryText
                                          historySession:historySession];
        }];
        return;
    }

    EZResultView *resultView = [self resultCellOfResult:result];
    // Dictionary HTML still needs its load and measurement lifecycle on expansion.
    if (resultView.result == result && !EZResultNeedsDictionaryHTMLHeight(result)) {
        [resultView updateExpandedState];
        [self updateCellWithResult:result reloadData:NO];
        // The cell is not reloaded, so sync its loading dots with the updated isLoading state.
        [resultView updateLoadingAnimation];
    } else {
        [self updateCellWithResult:result reloadData:YES];
    }
    // Direct interaction does not need the service-response coalescing delay.
    if (!self.isUpdatingWindowFrameInternally) {
        [self applyWindowHeight];
    }
}

/// Check that a delayed arrow action still targets the same service, result, and query.
- (BOOL)isArrowToggleStillValidForService:(EZQueryService *)service
                                   result:(EZQueryResult *)result
                                queryText:(NSString *)queryText {
    // Language detection may finish after input changes or service reloads.
    EZQueryService *currentService = [self serviceWithType:service.serviceTypeWithUniqueIdentifier];
    NSString *currentQueryText = self.queryModel.queryText ?: @"";
    return currentService == service
        && result.isShowing
        && !self.detectManager.isAwaitingCombinedOCRSource
        && [currentQueryText isEqualToString:queryText];
}

/// Run the action after language detection when the query still needs it.
- (void)performAfterLanguageDetectionIfNeeded:(void (^)(void))action {
    if (!self.queryModel.needDetectLanguage) {
        action();
        return;
    }

    [self detectQueryText:^(NSString *_Nonnull language) {
        action();
    }];
}

/// Reset stale expanded content and query again if the toggle is still valid.
- (void)requeryStaleExpandedResultIfToggleStillValid:(EZQueryResult *)result
                                             service:(EZQueryService *)service
                                           queryText:(NSString *)queryText
                                      historySession:(nullable NSObject *)historySession {
    if (![self isArrowToggleStillValidForService:service result:result queryText:queryText]) {
        return;
    }

    // Another callback may have cleared or replaced the stale result already.
    if (!result.hasShowingResult) {
        return;
    }

    NSString *resultQueryText = result.queryText ?: @"";
    if ([resultQueryText isEqualToString:queryText]) {
        return;
    }

    // Remove stale HTML before auto-querying the expanded service again.
    [self resetCellWithService:service autoQuery:YES historySession:historySession];
}

/// Query an expanded empty service if the toggle still targets this query.
- (void)queryExpandedServiceIfToggleStillValid:(EZQueryService *)service
                                        result:(EZQueryResult *)result
                                     queryText:(NSString *)queryText
                                historySession:(nullable NSObject *)historySession {
    if (![self isArrowToggleStillValidForService:service result:result queryText:queryText]) {
        return;
    }

    // Another callback may have produced a result while detection was running.
    if (result.isCombinedOCRInProgress || result.hasShowingResult) {
        return;
    }

    // A no-result expanded cell should query only after the guard passes.
    [self queryWithModel:self.queryModel service:service historySession:historySession];
}

#pragma mark - Row Mapping

- (NSInteger)resultCellOffset {
    NSInteger offset = 0;

    if (self.isInputFieldCellVisible) {
        offset += 1;
    }
    if (self.isSelectLanguageCellVisible) {
        offset += 1;
    }

    return offset;
}

- (EZQueryService *)serviceAtRow:(NSInteger)row {
    NSInteger index = row - [self resultCellOffset];
    if (index < 0 || index >= self.services.count) {
        MMLogError(@"error row: %ld, windowType: %ld", row, self.windowType);
        return nil;
    }

    EZQueryService *service = self.services[index];
    return service;
}

- (nullable EZQueryService *)serviceWithType:(NSString *)serviceTypeId {
    NSInteger index = [self.serviceTypeIds indexOfObject:serviceTypeId];
    if (index != NSNotFound) {
        return self.services[index];
    }
    return nil;
}

// Get tableView bounds in real time.
- (CGRect)tableViewContentBounds {
    CGRect rect = CGRectMake(0, 0, self.scrollView.width - 2 * EZHorizontalCellSpacing_10, self.scrollView.height);
    return rect;
}


#pragma mark - Update Window Height

- (void)updateWindowHeight {
    dispatch_block_on_main_safely(^{
        self.needsWindowHeightUpdate = YES;
        if (self.isUpdatingWindowFrameInternally || self.windowHeightUpdateScheduled) {
            return;
        }

        NSWindow *window = self.baseQueryWindow ?: self.view.window;
        if (!window.isVisible || window.inLiveResize) {
            [self applyWindowHeight];
            return;
        }

        // A fixed deadline merges bursts without starving continuous streams.
        self.windowHeightUpdateScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(EZWindowHeightCoalescingInterval * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            self.windowHeightUpdateScheduled = NO;
            if (!self.isUpdatingWindowFrameInternally && self.needsWindowHeightUpdate) {
                [self applyWindowHeight];
            }
        });
    });
}

- (void)applyWindowHeight {
    [self applyWindowHeightAnimated:YES];
}

- (CGFloat)windowHeightForTableViewContentHeight:(CGFloat)tableViewHeight {
    CGFloat height = [self getRestrainedScrollViewHeight:tableViewHeight];
    CGFloat maximumWindowHeight = [EZLayoutManager.shared maximumWindowSize:self.windowType].height;
    NSEdgeInsets insets = self.scrollView.contentInsets;
    return MIN(height + insets.top + insets.bottom + EZTitlebarHeight_28, maximumWindowHeight);
}

- (void)applyWindowHeightAnimated:(BOOL)allowsAnimation {
    self.needsWindowHeightUpdate = NO;
    EZResultGrowth resultGrowth = self.pendingResultGrowth;
    self.pendingResultGrowth = EZResultGrowthNone;
    EZBaseQueryWindow *queryWindow = self.baseQueryWindow;
    NSWindow *window = queryWindow ?: self.view.window;
    if (!window) {
        return;
    }

    [self.view layoutSubtreeIfNeeded];
    [self updateTableViewHeight];

    CGFloat tableViewHeight = [self getScrollViewContentHeight];
    CGFloat showingWindowHeight = [self windowHeightForTableViewContentHeight:tableViewHeight];

    // Use the window's current screen. The cached one only refreshes on clicks,
    // so on multi-monitor setups it can yank the window back to the old display.
    // window.screen picks the display with the largest overlap, which handles
    // cross-screen drags better than our own first-intersect lookup.
    NSScreen *currentScreen = window.screen ?: [EZCoordinateUtils screenForRect:window.frame] ?: NSScreen.mainScreen;
    CGRect screenVisibleFrame = currentScreen.visibleFrame;

    CGPoint topLeft = [EZCoordinateUtils getFrameTopLeftPoint:window.frame];
    NSValue *growthAnchor = queryWindow.resultGrowthAnchor;
    if (growthAnchor) {
        NSPoint anchor = growthAnchor.pointValue;
        // A title bar drag can move the window without sending windowWillMove:.
        if (fabs(topLeft.x - anchor.x) > EZLayoutGeometryTolerance_0_5 ||
            fabs(topLeft.y - anchor.y) > EZLayoutGeometryTolerance_0_5) {
            queryWindow.resultGrowthAnchor = nil;
            growthAnchor = nil;
        }
    }

    BOOL canMoveForResults = growthAnchor && !queryWindow.isPin;
    CGFloat visibleHeight = NSHeight(screenVisibleFrame);
    CGFloat heightToScreenBottom = topLeft.y - NSMinY(screenVisibleFrame);
    if (canMoveForResults) {
        showingWindowHeight = MIN(showingWindowHeight, visibleHeight);
    }
    if (!canMoveForResults || resultGrowth != EZResultGrowthBatch) {
        if (canMoveForResults && resultGrowth == EZResultGrowthIncremental) {
            CGFloat maximumHeight = [EZLayoutManager.shared maximumWindowSize:self.windowType].height;
            QueryWindowStreamingGrowth *growth = [QueryWindowStreamingGrowth
                calculateWithContentHeight:showingWindowHeight
                           availableHeight:heightToScreenBottom
                       visibleScreenHeight:visibleHeight
                       maximumWindowHeight:maximumHeight
                                     stage:self.streamingGrowthStage];
            if (growth.stage != self.streamingGrowthStage) {
                topLeft.y += growth.viewportHeight - heightToScreenBottom;
                heightToScreenBottom = growth.viewportHeight;
                self.streamingGrowthStage = growth.stage;
            }
        }
        // Keep the top edge fixed and scroll content beyond the usable space below it.
        CGFloat minimumWindowHeight = [EZLayoutManager.shared minimumWindowSize:self.windowType].height;
        showingWindowHeight = MIN(showingWindowHeight, MAX(heightToScreenBottom, minimumWindowHeight + EZTitlebarHeight_28));
    }

    CGRect newFrame = CGRectMake(topLeft.x, topLeft.y - showingWindowHeight, window.width, showingWindowHeight);
    CGRect safeFrame = [EZCoordinateUtils getSafeAreaFrame:newFrame inScreenVisibleFrame:screenVisibleFrame];
    CGFloat targetHeight = CGRectGetHeight(safeFrame);

    if (ez_frame_equal_with_tolerance(window.frame,
                                      safeFrame,
                                      EZLayoutGeometryTolerance_0_5)) {
        [self limitHeightOfWindow:window from:targetHeight to:targetHeight];
        return;
    }

    // Keep both heights reachable while the frame animates between them.
    [self limitHeightOfWindow:window
                         from:MIN(window.height, targetHeight)
                           to:MAX(window.height, targetHeight)];

    BOOL animate = allowsAnimation && window.isVisible && !window.inLiveResize &&
        !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    self.lastLayoutWidth = self.scrollView.contentSize.width;
    self.isUpdatingWindowFrameInternally = YES;
    if (growthAnchor) {
        queryWindow.resultGrowthAnchor = [NSValue valueWithPoint:[EZCoordinateUtils getFrameTopLeftPoint:safeFrame]];
    }
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = animate ? EZWindowHeightAnimationDuration : 0;
        context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        if (animate) {
            [[window animator] setFrame:safeFrame display:NO];
        } else {
            [window setFrame:safeFrame display:YES];
        }
    } completionHandler:^{
        [self limitHeightOfWindow:window from:targetHeight to:targetHeight];

        // Newly visible cells can measure their content during the window animation.
        [self updateTableViewHeight];
        BOOL contentHeightChanged = fabs([self getScrollViewContentHeight] - tableViewHeight) >= EZLayoutGeometryTolerance_0_5;
        self.isUpdatingWindowFrameInternally = NO;
        [self restoreFirstResponderIfWindowIsKey];
        if (self.resizeWindowBlock) {
            self.resizeWindowBlock();
        }
        if (self.needsWindowHeightUpdate || contentHeightChanged) {
            // Updates received during the animation have already been coalesced.
            [self applyWindowHeight];
        }
    }];
}

/// Users may only resize the window width; its height follows the content and the maximum window height.
- (void)limitHeightOfWindow:(NSWindow *)window from:(CGFloat)minHeight to:(CGFloat)maxHeight {
    CGFloat minimumWidth = [EZLayoutManager.shared minimumWindowSize:self.windowType].width;
    window.minSize = CGSizeMake(minimumWidth, minHeight);
    // Keep the system's unlimited default width.
    window.maxSize = CGSizeMake(FLT_MAX, maxHeight);
}

- (void)restoreFirstResponderIfWindowIsKey {
    if (self.baseQueryWindow.isKeyWindow && self.queryView.window == self.baseQueryWindow) {
        NSResponder *curr = self.baseQueryWindow.firstResponder;
        BOOL isFocusEmpty = (curr == nil || curr == self.baseQueryWindow || curr == self.baseQueryWindow.contentView);
        if (isFocusEmpty) {
            [self.baseQueryWindow makeFirstResponder:self.queryView.visibleTextView];
        }
    }
}

- (CGFloat)getRestrainedScrollViewHeight:(CGFloat)scrollViewContentHeight {
    CGFloat height = scrollViewContentHeight;

    CGSize minimumWindowSize = [EZLayoutManager.shared minimumWindowSize:self.windowType];
    CGSize maximumWindowSize = [EZLayoutManager.shared maximumWindowSize:self.windowType];

    height = MAX(height, minimumWindowSize.height);
    height = MIN(height, maximumWindowSize.height);

    return height;
}

/// Manually calculate tableView row height.
- (CGFloat)getScrollViewContentHeight {
    CGFloat scrollViewContentHeight = 0;

    NSInteger rowCount = [self numberOfRowsInTableView:self.tableView];
    for (int i = 0; i < rowCount; i++) {
        CGFloat rowHeight = [self tableView:self.tableView heightOfRow:i];
        //        MMLogInfo(@"row: %d, Height: %.1f", i, rowHeight);
        scrollViewContentHeight += (rowHeight + EZVerticalCellSpacing_7);
    }
    //    MMLogInfo(@"scrollViewContentHeight: %.1f", scrollViewContentHeight);


    return scrollViewContentHeight;
}

/// Auto calculate documentView height.
- (CGFloat)getContentHeight {
    // Modify scrollView height to 0, to get actual tableView content height, avoid blank view.
    self.scrollView.height = 0;

    CGFloat documentViewHeight = self.scrollView.documentView.height; // actually is tableView height
    //    MMLogInfo(@"documentView height: %@", @(documentViewHeight));

    return documentViewHeight;
}

- (CGFloat)miniQueryViewHeight {
    CGFloat miniInputViewHeight = [[EZLayoutManager shared] inputViewMinHeight:self.windowType];
    CGFloat queryViewHeight = miniInputViewHeight + EZQueryViewExceptInputViewHeight;
    return queryViewHeight;
}

#pragma mark - Auto play English word

- (void)autoPlayEnglishWordAudio {
    if (!self.config.autoPlayAudio) {
        return;
    }

    BOOL isEnglishWord = [self.queryText isEnglishWordWithLanguage:self.queryModel.queryFromLanguage];
    if (!isEnglishWord) {
        return;
    }

    MMLogInfo(@"Auto play English word audio");
    [self togglePlayQueryText:YES];
}

#pragma mark -

/// Auto copy translated text.
- (void)autoCopyTranslatedTextOfService:(EZQueryService *)service {
    if (![self.config autoCopyFirstTranslatedText]) {
        service.autoCopyTranslatedTextBlock = nil;
        return;
    }

    [service setAutoCopyTranslatedTextBlock:^(EZQueryResult *result, NSError *error) {
        if (!result.htmlString.length) {
            [result.copiedText copyToPasteboard];
            return;
        }

        mm_weakify(result);
        [result setDidFinishLoadingHTMLBlock:^{
            mm_strongify(result);
            [result.copiedText copyToPasteboard];
        }];
    }];
}

- (BOOL)isInputFieldCellAtRow:(NSInteger)row {
    return row == self.inputFieldCellIndex && self.isInputFieldCellVisible;
}

- (BOOL)isSelectLanguageCellAtRow:(NSInteger)row {
    return row == self.selectLanguageCellIndex && self.isSelectLanguageCellVisible;
}

@end
