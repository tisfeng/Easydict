//
//  EZResultView.h
//  Easydict
//
//  Created by tisfeng on 2022/11/9.
//  Copyright © 2022 izual. All rights reserved.
//

#import <Cocoa/Cocoa.h>
#import "EZWordResultView.h"

@class EZQueryResult;
@class EZQueryService;

NS_ASSUME_NONNULL_BEGIN

static const CGFloat EZResultViewMiniHeight = 30;

// ???: If don't inherit from NSTableRowView, NSTextField in cell cannot selectable.
@interface EZResultView : NSView

@property (nonatomic, strong) EZQueryResult *result;
@property (nonatomic, strong) EZQueryService *service;

@property (nonatomic, strong) EZWordResultView *wordResultView;

/// Put the service bar below the result instead of above it, so the result text starts at the top.
@property (nonatomic, assign) BOOL showsServiceBarBelowResult;


@property (nonatomic, copy) void (^clickArrowBlock)(EZQueryResult *result);
@property (nonatomic, copy) void (^retryBlock)(EZQueryResult *result);

@property (nonatomic, copy) void (^queryTextBlock)(NSString *word);

- (void)updateLoadingAnimation;
- (void)updateExpandedState;

@end

NS_ASSUME_NONNULL_END
