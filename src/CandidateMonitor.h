#pragma once
#import <Cocoa/Cocoa.h>

@interface UKCandidateMonitor : NSObject

@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, readonly, copy) NSArray<NSString *> *candidates;
@property (nonatomic, readonly, assign) NSInteger selectedIndex;
@property (nonatomic, copy) void (^onCandidatesChanged)(NSArray<NSString *> *candidates, NSInteger selectedIndex);

- (void)start;
- (void)stop;
// Pause polling when the on-screen keyboard is hidden to keep idle CPU at 0%.
- (void)setActive:(BOOL)active;
// Trigger a fast poll right after typing or paging.
- (void)requestImmediatePoll;
// Notify that a potentially committing key (Space, Return, Escape, Backspace, or digit) was pressed.
- (void)notifyPossibleCommitKey;
// Immediately clear any displayed candidates (e.g. after switching input source).
- (void)clearCandidates;
// Commit candidate at 0-based index (AXPress first, then 1..9 key fallback).
- (void)selectCandidateAtIndex:(NSUInteger)index;
// Turn candidate page forward (=) or backward (-).
- (void)pageCandidatesForward:(BOOL)forward;

@end
