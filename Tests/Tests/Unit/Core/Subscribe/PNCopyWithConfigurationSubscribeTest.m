#import "PNRecordableTestCase.h"
#import <OCMock/OCMock.h>
#import <PubNub/PubNub+CorePrivate.h>
#import <PubNub/PNStatus+Private.h>
#import "PubNub+SubscribePrivate.h"
#import "PNSubscribeStatus+Private.h"
#import "PNTransportConfiguration+Private.h"
#import "PNTransportRequest+Private.h"
#import "PNBaseRequest+Private.h"
#import "PNURLSessionTransport.h"
#import <PubNub/PNLock.h>


#pragma mark Slow subscribe protocol

/// URL protocol that holds subscribe requests indefinitely (simulating a slow / non-responsive origin).
///
/// The protocol accepts `/v2/subscribe/` requests and never calls `-[NSURLProtocolClient URLProtocolDidFinishLoading:]`,
/// effectively simulating a connection that has been established but never receives a response.
/// Call `+completeAllPendingWithError:` to finish all in-flight requests with the specified error.
@interface PNSlowSubscribeProtocol : NSURLProtocol

#pragma mark -

@end

static NSMutableArray<PNSlowSubscribeProtocol *> *_pendingProtocols;
static dispatch_queue_t _pendingProtocolsQueue;


#pragma mark - Slow protocol implementation

@implementation PNSlowSubscribeProtocol

+ (void)initialize {
    if (self == [PNSlowSubscribeProtocol class]) {
        _pendingProtocols = [NSMutableArray new];
        _pendingProtocolsQueue = dispatch_queue_create("com.pubnub.test.slow-subscribe", DISPATCH_QUEUE_SERIAL);
    }
}

+ (void)reset {
    dispatch_sync(_pendingProtocolsQueue, ^{
        [_pendingProtocols removeAllObjects];
    });
}

+ (NSUInteger)pendingCount {
    __block NSUInteger count;
    dispatch_sync(_pendingProtocolsQueue, ^{
        count = _pendingProtocols.count;
    });
    return count;
}

/// Finish all in-flight requests with the given error (simulating a network failure).
+ (void)completeAllPendingWithError:(NSError *)error {
    __block NSArray<PNSlowSubscribeProtocol *> *snapshot;
    dispatch_sync(_pendingProtocolsQueue, ^{
        snapshot = [_pendingProtocols copy];
        [_pendingProtocols removeAllObjects];
    });

    for (PNSlowSubscribeProtocol *protocol in snapshot) {
        [protocol.client URLProtocol:protocol didFailWithError:error];
    }
}

/// Finish all in-flight requests with a successful HTTP 200 subscribe response.
+ (void)completeAllPendingWithSuccess {
    __block NSArray<PNSlowSubscribeProtocol *> *snapshot;
    dispatch_sync(_pendingProtocolsQueue, ^{
        snapshot = [_pendingProtocols copy];
        [_pendingProtocols removeAllObjects];
    });

    for (PNSlowSubscribeProtocol *protocol in snapshot) {
        NSData *data = [@"{\"t\":{\"t\":\"17000000000000000\",\"r\":2},\"m\":[]}"
                        dataUsingEncoding:NSUTF8StringEncoding];
        NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:protocol.request.URL
                                                                  statusCode:200
                                                                 HTTPVersion:@"HTTP/1.1"
                                                                headerFields:@{@"Content-Type": @"application/json"}];
        [protocol.client URLProtocol:protocol didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        [protocol.client URLProtocol:protocol didLoadData:data];
        [protocol.client URLProtocolDidFinishLoading:protocol];
    }
}

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    return [request.URL.path containsString:@"/v2/subscribe/"];
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    dispatch_sync(_pendingProtocolsQueue, ^{
        [_pendingProtocols addObject:self];
    });
}

- (void)stopLoading {
    dispatch_sync(_pendingProtocolsQueue, ^{
        [_pendingProtocols removeObject:self];
    });
}

#pragma mark -


@end


#pragma mark - Subscriber state constants

/// Mirror of the PNSubscriberState enum defined in PNSubscriber.m (not exposed in any public/private header).
static const NSUInteger PNTestInitializedSubscriberState = 0;
static const NSUInteger PNTestDisconnectedSubscriberState = 1;
static const NSUInteger PNTestDisconnectedUnexpectedlySubscriberState = 2;
static const NSUInteger PNTestConnectedSubscriberState = 3;
static const NSUInteger PNTestAccessRightsErrorSubscriberState = 4;


#pragma mark - Private subscriber methods exposure

@interface PNSubscriber (CopyTestAccess)

/// Current subscriber state (PNSubscriberState, stored as NSUInteger).
@property (assign, nonatomic) NSUInteger currentState;

/// Current time token used in subscribe loop.
@property (strong, nonatomic) NSNumber *currentTimeToken;

/// Previous time token.
@property (strong, nonatomic) NSNumber *lastTimeToken;

/// Subscription channels set.
@property (strong, nonatomic, readonly) NSMutableSet<NSString *> *channelsSet;

/// Isolation lock guarding subscriber state mutations.
@property (strong, nonatomic, readonly) PNLock *lock;

/// Handle subscribe status (success or failure).
- (void)handleSubscriptionStatus:(PNSubscribeStatus *)status;

/// Start subscribe cycle.
- (void)subscribe:(BOOL)initialSubscribe
   usingTimeToken:(nullable NSNumber *)timeToken
        withState:(nullable NSDictionary<NSString *, id> *)state
  queryParameters:(nullable NSDictionary *)queryParameters
       completion:(nullable PNSubscriberCompletionBlock)block;

@end


NS_ASSUME_NONNULL_BEGIN

#pragma mark - Interface declaration

@interface PNCopyWithConfigurationSubscribeTest : PNRecordableTestCase

/// Live clients created by mid-subscribe tests that must be torn down to stop leaked async completions from polluting
/// the next test.
@property (strong, nonatomic) NSMutableArray<PubNub *> *liveClients;

/// Live transports whose `NSURLSession` must be invalidated in teardown.
@property (strong, nonatomic) NSMutableArray<PNURLSessionTransport *> *liveTransports;

@end

NS_ASSUME_NONNULL_END


#pragma mark - Tests

@implementation PNCopyWithConfigurationSubscribeTest


#pragma mark - VCR configuration

- (BOOL)shouldSetupVCR {
    return NO;
}

#pragma mark - Setup / Teardown

- (void)setUp {
    [super setUp];
    [PNSlowSubscribeProtocol reset];
    self.liveClients = [NSMutableArray new];
    self.liveTransports = [NSMutableArray new];
}

- (void)tearDown {
    // Stop the subscribe loop on every live client before dropping references. A timed-out mid-subscribe test leaves an
    // in-flight subscribe whose continuation keeps scheduling new requests. If we invalidated the session instead, that
    // continuation would try to create a task on an invalidated session and NSURLSession would throw, crashing the test
    // runner. Cancelling subscribe operations halts the loop cleanly so no further tasks are created.
    for (PubNub *client in self.liveClients) {
        [client cancelSubscribeOperations];
    }

    [PNSlowSubscribeProtocol reset];

    // Drain any completion already dispatched to the main queue so it fires before the next test starts.
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];

    [self.liveTransports removeAllObjects];
    [self.liveClients removeAllObjects];

    [super tearDown];
}

/// Register a client and transport for teardown cleanup.
- (void)trackLiveClient:(PubNub *)client transport:(PNURLSessionTransport *)transport {
    if (client) [self.liveClients addObject:client];
    if (transport) [self.liveTransports addObject:transport];
}

/// Block until every pending state mutation on the subscriber has committed.
///
/// `addChannels:` and the `currentState`/time-token setters write through `-[PNLock writeAccessWithBlock:]`, which is a
/// `dispatch_barrier_async` — the write is queued, not applied inline. `inheritStateFromSubscriber:` then reads the
/// backing sets directly without taking the lock. A synchronous read submitted after those writes is FIFO-ordered
/// behind them, so when it returns the writes have committed. Without this drain the inherit read races the async write
/// and intermittently sees an empty channel set / Initialized state.
- (void)drainSubscriberState:(PNSubscriber *)subscriber {
    [subscriber.lock syncReadAccessWithBlock:^{}];
}


#pragma mark - Tests :: State inheritance during mid-subscribe

/// Test that `inheritStateFromSubscriber:` preserves the source subscriber's `Initialized` state when the source has
/// not yet completed its initial subscribe handshake.
///
/// When the source subscriber has channels but is still in `PNInitializedSubscriberState` (initial subscribe in-flight),
/// the new subscriber should inherit that same `Initialized` state — not jump to `Disconnected`. This ensures that
/// `copyWithConfiguration:` continuation logic can detect the incomplete handshake and use an initial subscribe
/// (`subscribe:YES`) instead of a long-poll continuation.
- (void)testInheritStatePreservesInitializedWhenSourceHasNotConnected {
    PNSubscriber *source = self.client.subscriberManager;
    [source addChannels:@[@"test-channel"]];
    [self drainSubscriberState:source];

    // Source is freshly initialized — still in PNInitializedSubscriberState (no subscribe response yet).
    XCTAssertEqual(source.currentState, PNTestInitializedSubscriberState,
                   @"Source subscriber should be in Initialized state before subscribe completes");

    PubNub *newClient = [PubNub clientWithConfiguration:self.client.configuration
                                          callbackQueue:dispatch_get_main_queue()];
    [newClient.subscriberManager inheritStateFromSubscriber:source];

    XCTAssertEqual(newClient.subscriberManager.currentState, PNTestInitializedSubscriberState,
                   @"New subscriber should inherit Initialized state from source that hasn't connected yet");
    XCTAssertTrue([newClient.subscriberManager.channelsSet containsObject:@"test-channel"],
                  @"Channels should be inherited");
}

/// Test that `inheritStateFromSubscriber:` keeps the `Connected` state when the source subscriber was connected.
///
/// The new subscriber inherits everything needed to be connected (objects, time token) and continues the loop with a
/// non-initial subscribe, which never moves the subscriber to `Connected`. If it started as `Disconnected`, it would
/// stay there and a later subscribe failure would not be reported to listeners.
- (void)testInheritStateKeepsConnectedWhenSourceWasConnected {
    PNSubscriber *source = self.client.subscriberManager;
    [source addChannels:@[@"test-channel"]];
    source.currentState = PNTestConnectedSubscriberState;
    source.currentTimeToken = @17000000000000000;
    [self drainSubscriberState:source];

    PubNub *newClient = [PubNub clientWithConfiguration:self.client.configuration
                                          callbackQueue:dispatch_get_main_queue()];
    [newClient.subscriberManager inheritStateFromSubscriber:source];

    XCTAssertEqual(newClient.subscriberManager.currentState, PNTestConnectedSubscriberState,
                   @"New subscriber should stay Connected when source was Connected");
    XCTAssertTrue([newClient.subscriberManager.channelsSet containsObject:@"test-channel"],
                  @"Channels should be inherited");
    XCTAssertEqualObjects(newClient.subscriberManager.currentTimeToken, @17000000000000000,
                          @"Should inherit the non-zero time token from connected source");
}

/// Test that `inheritStateFromSubscriber:` sets `Disconnected` when the source was not connected (for example after an
/// unexpected disconnect) and had objects: the subscription loop was not active.
- (void)testInheritStateSetsDisconnectedWhenSourceWasDisconnectedUnexpectedly {
    PNSubscriber *source = self.client.subscriberManager;
    [source addChannels:@[@"test-channel"]];
    source.currentState = PNTestDisconnectedUnexpectedlySubscriberState;
    [self drainSubscriberState:source];

    PubNub *newClient = [PubNub clientWithConfiguration:self.client.configuration
                                          callbackQueue:dispatch_get_main_queue()];
    [newClient.subscriberManager inheritStateFromSubscriber:source];

    XCTAssertEqual(newClient.subscriberManager.currentState, PNTestDisconnectedSubscriberState,
                   @"New subscriber should be Disconnected when source was not connected");
}

/// Test that `inheritStateFromSubscriber:` copies time tokens from the source.
///
/// When `copyWithConfiguration:` is called mid-subscribe, the source's `currentTimeToken` is `0` (initial subscribe
/// resets it). The new subscriber should inherit this `0` value.
- (void)testInheritStateCopiesZeroTimeTokenDuringInitialSubscribe {
    PNSubscriber *source = self.client.subscriberManager;
    [source addChannels:@[@"test-channel"]];
    source.currentTimeToken = @0;
    source.lastTimeToken = @12345;
    [self drainSubscriberState:source];

    PubNub *newClient = [PubNub clientWithConfiguration:self.client.configuration
                                          callbackQueue:dispatch_get_main_queue()];
    [newClient.subscriberManager inheritStateFromSubscriber:source];

    XCTAssertEqualObjects(newClient.subscriberManager.currentTimeToken, @0,
                          @"Should inherit the zero time token from mid-subscribe source");
    XCTAssertEqualObjects(newClient.subscriberManager.lastTimeToken, @12345,
                          @"Should inherit the last time token from source");
}


#pragma mark - Tests :: Unexpected disconnect after copyWithConfiguration during mid-subscribe

/// Test that when `copyWithConfiguration:` is called while the original client's initial subscribe is in-flight and the
/// new client's initial subscribe fails with a network error, the `PNUnexpectedDisconnectCategory` status is delivered to
/// listeners.
///
/// ## Scenario:
/// 1. Client A starts subscribing (TT=0) but the connection is slow — response hasn't arrived yet.
/// 2. `copyWithConfiguration:completion:` creates Client B, inheriting state from A.
///    - After fix: `inheritStateFromSubscriber:` preserves `PNInitializedSubscriberState` and `_currentTimeToken = 0`.
/// 3. Client B's continuation detects the `Initialized` state and calls `subscribe:YES` (initial subscribe).
/// 4. That subscribe request fails with a network error.
///
/// ## Expected (after fix):
/// Listeners should receive a status with `PNUnexpectedDisconnectCategory`.
/// The `Initialized → DisconnectedUnexpectedly` transition is in the allowed set, so `updateStateTo:` handles it.
- (void)testCopyWithConfigurationDuringMidSubscribeNotifiesUnexpectedDisconnectOnNetworkFailure {
    // Set up transport that holds subscribe requests without completing them.
    PNURLSessionTransport *transport = [PNURLSessionTransport new];
    PNTransportConfiguration *config = [PNTransportConfiguration new];
    config.maximumConnections = 1;
    [transport setupWithConfiguration:config];

    NSURLSessionConfiguration *sessionConfig = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    sessionConfig.protocolClasses = @[[PNSlowSubscribeProtocol class]];
    NSOperationQueue *queue = [NSOperationQueue new];
    queue.maxConcurrentOperationCount = 1;
    NSURLSession *testSession = [NSURLSession sessionWithConfiguration:sessionConfig delegate:nil delegateQueue:queue];
    [transport setValue:testSession forKey:@"session"];

    // Replace client's subscription transport with the slow one.
    self.client.subscriptionNetwork = transport;
    [self trackLiveClient:self.client transport:transport];

    // Step 1: Start subscribing on the original client. The subscribe request will hang (slow origin).
    [self.client.subscriberManager addChannels:@[@"test-channel"]];
    [self drainSubscriberState:self.client.subscriberManager];
    [self.client.subscriberManager subscribe:YES usingTimeToken:@0 withState:nil queryParameters:nil completion:nil];
    
    // Wait for the slow protocol to capture the original client's request.
    [self waitForCondition:^BOOL {
        return [PNSlowSubscribeProtocol pendingCount] > 0;
    } withTimeout:3.0 description:@"Initial subscribe request should be in-flight"];

    // Drain the original client's pending request so it doesn't interfere with the new client's.
    [PNSlowSubscribeProtocol reset];

    // Step 2: Create a new client via copyWithConfiguration (simulated).
    PNConfiguration *newConfig = [self.client.configuration copy];
    PubNub *newClient = [PubNub clientWithConfiguration:newConfig
                                          callbackQueue:dispatch_get_main_queue()];
    [newClient.subscriberManager inheritStateFromSubscriber:self.client.subscriberManager];
    [newClient.listenersManager inheritStateFromListener:self.client.listenersManager];
    [newClient removeListener:(id <PNEventsListener>)self.client];

    // Verify preconditions: after fix, new subscriber should be Initialized (source hadn't connected).
    XCTAssertEqual(newClient.subscriberManager.currentState, PNTestInitializedSubscriberState,
                   @"New subscriber should inherit Initialized state from mid-subscribe source");
    XCTAssertEqualObjects(newClient.subscriberManager.currentTimeToken, @0,
                          @"New subscriber should have TT=0 (inherited from mid-subscribe source)");

    // Step 3: Set up transport for the new client that will fail with a network error.
    PNURLSessionTransport *failTransport = [PNURLSessionTransport new];
    PNTransportConfiguration *failConfig = [PNTransportConfiguration new];
    failConfig.maximumConnections = 1;
    [failTransport setupWithConfiguration:failConfig];

    NSURLSessionConfiguration *failSessionConfig = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    failSessionConfig.protocolClasses = @[[PNSlowSubscribeProtocol class]];
    NSOperationQueue *failQueue = [NSOperationQueue new];
    failQueue.maxConcurrentOperationCount = 1;
    NSURLSession *failSession = [NSURLSession sessionWithConfiguration:failSessionConfig
                                                              delegate:nil
                                                         delegateQueue:failQueue];
    [failTransport setValue:failSession forKey:@"session"];
    newClient.subscriptionNetwork = failTransport;
    [self trackLiveClient:newClient transport:failTransport];

    // Step 4: Listen for unexpected disconnect on the new client.
    XCTestExpectation *unexpectedDisconnectExpectation =
        [self expectationWithDescription:@"Should receive PNUnexpectedDisconnectCategory"];
    unexpectedDisconnectExpectation.assertForOverFulfill = YES;

    [self addStatusHandlerForClient:newClient withBlock:^(PubNub *client, PNSubscribeStatus *status, BOOL *remove) {
        if (status.category == PNUnexpectedDisconnectCategory) {
            *remove = YES;
            [unexpectedDisconnectExpectation fulfill];
        }
    }];

    // Step 5: Trigger subscription restoration (the real code path from copyWithConfiguration:).
    [newClient.subscriberManager continueSubscriptionCycleIfRequiredRestoringSubscription:YES completion:nil];

    // Wait for the NEW client's subscribe request to be captured (pending count was 0 after reset).
    [self waitForCondition:^BOOL {
        return [PNSlowSubscribeProtocol pendingCount] > 0;
    } withTimeout:3.0 description:@"New client's subscribe request should be in-flight"];

    // Step 6: Simulate network failure — only the new client's request is pending now.
    NSError *networkError = [NSError errorWithDomain:NSURLErrorDomain
                                                code:NSURLErrorNetworkConnectionLost
                                            userInfo:nil];
    [PNSlowSubscribeProtocol completeAllPendingWithError:networkError];

    // Step 7: Verify that the unexpected disconnect status is delivered.
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}


/// Test that when `copyWithConfiguration:` is called during mid-subscribe and the new client's initial subscribe succeeds,
/// listeners receive a `PNConnectedCategory` status.
///
/// This validates the success path: `PNInitializedSubscriberState → PNConnectedSubscriberState` with TT=0 triggers
/// `PNConnectedCategory`, which is a valid transition.
- (void)testCopyWithConfigurationDuringMidSubscribeNotifiesConnectedOnSuccess {
    // Step 1: Set up original client with channels (simulating mid-subscribe).
    [self.client.subscriberManager addChannels:@[@"test-channel"]];
    self.client.subscriberManager.currentTimeToken = @0;
    [self drainSubscriberState:self.client.subscriberManager];

    // Step 2: Create new client and inherit state.
    PNConfiguration *newConfig = [self.client.configuration copy];
    PubNub *newClient = [PubNub clientWithConfiguration:newConfig
                                          callbackQueue:dispatch_get_main_queue()];
    [newClient.subscriberManager inheritStateFromSubscriber:self.client.subscriberManager];
    [newClient.listenersManager inheritStateFromListener:self.client.listenersManager];
    [newClient removeListener:(id <PNEventsListener>)self.client];

    // Step 3: Set up transport that will succeed.
    PNURLSessionTransport *successTransport = [PNURLSessionTransport new];
    PNTransportConfiguration *transportConfig = [PNTransportConfiguration new];
    transportConfig.maximumConnections = 1;
    [successTransport setupWithConfiguration:transportConfig];

    NSURLSessionConfiguration *sessionConfig = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    sessionConfig.protocolClasses = @[[PNSlowSubscribeProtocol class]];
    NSOperationQueue *opQueue = [NSOperationQueue new];
    opQueue.maxConcurrentOperationCount = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:sessionConfig delegate:nil delegateQueue:opQueue];
    [successTransport setValue:session forKey:@"session"];
    newClient.subscriptionNetwork = successTransport;
    [self trackLiveClient:newClient transport:successTransport];

    // Step 4: Listen for connected status.
    XCTestExpectation *connectedExpectation =
        [self expectationWithDescription:@"Should receive PNConnectedCategory"];

    [self addStatusHandlerForClient:newClient withBlock:^(PubNub *client, PNSubscribeStatus *status, BOOL *remove) {
        if (status.category == PNConnectedCategory) {
            *remove = YES;
            [connectedExpectation fulfill];
        }
    }];

    // Step 5: Trigger subscription restoration (the real code path from copyWithConfiguration:).
    [newClient.subscriberManager continueSubscriptionCycleIfRequiredRestoringSubscription:YES completion:nil];

    // Wait for the request to be captured, then complete it successfully.
    [self waitForCondition:^BOOL {
        return [PNSlowSubscribeProtocol pendingCount] > 0;
    } withTimeout:3.0 description:@"Subscribe request should be in-flight"];

    [PNSlowSubscribeProtocol completeAllPendingWithSuccess];

    // Step 6: Verify connected status.
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}


#pragma mark - Tests :: State transition validation

/// Verify that listener notification works correctly for the `Initialized → DisconnectedUnexpectedly` transition.
///
/// This is the key transition for the mid-subscribe `copyWithConfiguration:` scenario. After the fix, the new subscriber
/// inherits `Initialized` state and uses `subscribe:YES`. If that fails, the `Initialized → DisconnectedUnexpectedly`
/// transition must fire `PNUnexpectedDisconnectCategory` to listeners.
- (void)testInitializedToUnexpectedDisconnectTransitionNotifiesListeners {
    PNSubscriber *subscriber = self.client.subscriberManager;
    [subscriber addChannels:@[@"test-channel"]];

    // Subscriber starts in PNInitializedSubscriberState by default.
    XCTAssertEqual(subscriber.currentState, PNTestInitializedSubscriberState);

    XCTestExpectation *statusExpectation =
        [self expectationWithDescription:@"Should notify unexpected disconnect from Initialized state"];

    [self addStatusHandlerForClient:self.client withBlock:^(PubNub *client, PNSubscribeStatus *status, BOOL *remove) {
        if (status.category == PNUnexpectedDisconnectCategory) {
            *remove = YES;
            [statusExpectation fulfill];
        }
    }];

    PNSubscribeStatus *errorStatus = [PNSubscribeStatus objectWithOperation:PNSubscribeOperation
                                                                   category:PNTimeoutCategory
                                                                   response:nil];
    [subscriber handleSubscriptionStatus:errorStatus];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}


#pragma mark - Tests :: Listener inheritance (union vs replace)

/// Verify that `inheritStateFromListener:` merges (unions) listeners rather than replacing them.
///
/// When `copyWithConfiguration:` creates a new PubNub client, the client adds itself as a listener during `init`.
/// Then `inheritStateFromListener:` is called to copy listeners from the old client. Before the fix, this **replaced**
/// the listener tables, wiping out the new client's self-listener. After the fix, it **unions** them so the new client
/// retains its self-listener and gains the old client's listeners.
- (void)testInheritStateFromListenerMergesInsteadOfReplacing {
    // Create a new client — it adds itself as a listener during init.
    PNConfiguration *newConfig = [self.client.configuration copy];
    PubNub *newClient = [PubNub clientWithConfiguration:newConfig
                                          callbackQueue:dispatch_get_main_queue()];

    // Verify newClient is in its own listener list.
    NSHashTable *listenersBeforeInherit = [newClient.listenersManager valueForKey:@"stateListeners"];

    // Wait for async dispatch in addListener to complete.
    XCTestExpectation *dispatchExpectation = [self expectationWithDescription:@"Listener dispatch"];
    dispatch_async([newClient.listenersManager valueForKey:@"resourceAccessQueue"], ^{
        [dispatchExpectation fulfill];
    });
    [self waitForExpectationsWithTimeout:2.0 handler:nil];

    XCTAssertTrue([listenersBeforeInherit containsObject:newClient],
                  @"New client should be in its own state listeners after init");

    // Now inherit from the original client (which has its own self-listener).
    [newClient.listenersManager inheritStateFromListener:self.client.listenersManager];

    // Wait for async dispatch in inheritStateFromListener to complete.
    XCTestExpectation *inheritExpectation = [self expectationWithDescription:@"Inherit dispatch"];
    dispatch_async([newClient.listenersManager valueForKey:@"resourceAccessQueue"], ^{
        [inheritExpectation fulfill];
    });
    [self waitForExpectationsWithTimeout:2.0 handler:nil];

    NSHashTable *listenersAfterInherit = [newClient.listenersManager valueForKey:@"stateListeners"];

    // After union, newClient should still be in the list (not wiped out by the old client's listeners).
    XCTAssertTrue([listenersAfterInherit containsObject:newClient],
                  @"New client must remain in state listeners after inheritStateFromListener: (union, not replace)");
}


#pragma mark - Tests :: continueSubscriptionCycleIfRequiredRestoringSubscription:completion: initial subscribe detection

/// Verify that `continueSubscriptionCycleIfRequiredRestoringSubscription:completion:` calls `subscribe:YES` when restoring
/// and the subscriber is in `PNInitializedSubscriberState`, triggering a proper initial subscribe handshake.
- (void)testContinuationUsesInitialSubscribeWhenStateIsInitialized {
    PNSubscriber *subscriber = self.client.subscriberManager;
    [subscriber addChannels:@[@"test-channel"]];

    // State is Initialized (default) — continuation should detect this and use subscribe:YES.
    XCTAssertEqual(subscriber.currentState, PNTestInitializedSubscriberState);

    // Partial mock on the subscriber to intercept subscribe:usingTimeToken:withState:queryParameters:completion:
    // and verify the initialSubscribe argument.
    __block BOOL capturedInitialSubscribe = NO;
    __block BOOL subscribeCalled = NO;
    id subscriberMock = [self mockForObject:subscriber];
    OCMStub([subscriberMock subscribe:YES
                       usingTimeToken:[OCMArg any]
                            withState:[OCMArg any]
                      queryParameters:[OCMArg any]
                           completion:[OCMArg any]])
        .andDo(^(__unused NSInvocation *invocation) {
            capturedInitialSubscribe = YES;
            subscribeCalled = YES;
        });

    OCMStub([subscriberMock subscribe:NO
                       usingTimeToken:[OCMArg any]
                            withState:[OCMArg any]
                      queryParameters:[OCMArg any]
                           completion:[OCMArg any]])
        .andDo(^(__unused NSInvocation *invocation) {
            capturedInitialSubscribe = NO;
            subscribeCalled = YES;
        });

    [subscriber continueSubscriptionCycleIfRequiredRestoringSubscription:YES completion:nil];

    XCTAssertTrue(subscribeCalled, @"subscribe:usingTimeToken:... should have been called");
    XCTAssertTrue(capturedInitialSubscribe,
                  @"Continuation from Initialized state should call subscribe:YES (initial subscribe)");
}

/// Verify that `continueSubscriptionCycleIfRequiredRestoringSubscription:completion:` calls `subscribe:NO` when restoring
/// and the subscriber is in `PNConnectedSubscriberState`, using the existing timetoken for a long-poll continuation.
- (void)testContinuationUsesLongPollWhenStateIsConnected {
    PNSubscriber *subscriber = self.client.subscriberManager;
    [subscriber addChannels:@[@"test-channel"]];
    subscriber.currentState = PNTestConnectedSubscriberState;
    subscriber.currentTimeToken = @17000000000000000;

    __block BOOL capturedInitialSubscribe = YES;
    __block BOOL subscribeCalled = NO;
    id subscriberMock = [self mockForObject:subscriber];
    OCMStub([subscriberMock subscribe:YES
                       usingTimeToken:[OCMArg any]
                            withState:[OCMArg any]
                      queryParameters:[OCMArg any]
                           completion:[OCMArg any]])
        .andDo(^(__unused NSInvocation *invocation) {
            capturedInitialSubscribe = YES;
            subscribeCalled = YES;
        });

    OCMStub([subscriberMock subscribe:NO
                       usingTimeToken:[OCMArg any]
                            withState:[OCMArg any]
                      queryParameters:[OCMArg any]
                           completion:[OCMArg any]])
        .andDo(^(__unused NSInvocation *invocation) {
            capturedInitialSubscribe = NO;
            subscribeCalled = YES;
        });

    [subscriber continueSubscriptionCycleIfRequiredRestoringSubscription:YES completion:nil];

    XCTAssertTrue(subscribeCalled, @"subscribe:usingTimeToken:... should have been called");
    XCTAssertFalse(capturedInitialSubscribe,
                   @"Continuation from Connected state should call subscribe:NO (long-poll)");
}


/// Verify that `continueSubscriptionCycleIfRequiredRestoringSubscription:completion:` calls `subscribe:YES` when restoring
/// and the subscriber is in `PNDisconnectedSubscriberState` with a non-zero time token (copy of a client which lost its
/// subscribe loop after a timeout or 403). A non-initial subscribe would never leave `Disconnected`.
- (void)testContinuationUsesInitialSubscribeWhenStateIsDisconnected {
    PNSubscriber *subscriber = self.client.subscriberManager;
    [subscriber addChannels:@[@"test-channel"]];
    subscriber.currentState = PNTestDisconnectedSubscriberState;
    subscriber.currentTimeToken = @17000000000000000;

    __block BOOL capturedInitialSubscribe = NO;
    __block BOOL subscribeCalled = NO;
    id subscriberMock = [self mockForObject:subscriber];
    OCMStub([subscriberMock subscribe:YES
                       usingTimeToken:[OCMArg any]
                            withState:[OCMArg any]
                      queryParameters:[OCMArg any]
                           completion:[OCMArg any]])
        .andDo(^(__unused NSInvocation *invocation) {
            capturedInitialSubscribe = YES;
            subscribeCalled = YES;
        });

    OCMStub([subscriberMock subscribe:NO
                       usingTimeToken:[OCMArg any]
                            withState:[OCMArg any]
                      queryParameters:[OCMArg any]
                           completion:[OCMArg any]])
        .andDo(^(__unused NSInvocation *invocation) {
            capturedInitialSubscribe = NO;
            subscribeCalled = YES;
        });

    [subscriber continueSubscriptionCycleIfRequiredRestoringSubscription:YES completion:nil];

    XCTAssertTrue(subscribeCalled, @"subscribe:usingTimeToken:... should have been called");
    XCTAssertTrue(capturedInitialSubscribe,
                  @"Continuation from Disconnected state should call subscribe:YES (initial subscribe)");
}


#pragma mark - Tests :: copyWithConfiguration unsubscribe behavior

/// Verify that `copyWithConfiguration:completion:` does **not** trigger an unsubscribe when only `authKey` changes.
///
/// When a token expires and is refreshed, the client should seamlessly continue its subscription on the new instance
/// without sending a leave request with the old (possibly expired) credentials. The new client inherits subscriber state
/// and resubscribes with the fresh auth key automatically.
- (void)testCopyWithConfigurationDoesNotUnsubscribeWhenOnlyAuthKeyChanges {
    [self.client.subscriberManager addChannels:@[@"test-channel"]];
    self.client.subscriberManager.currentState = PNTestConnectedSubscriberState;

    id clientMock = [self mockForObject:self.client];

    OCMReject([clientMock unsubscribeFromChannels:[OCMArg any]
                                           groups:[OCMArg any]
                                     withPresence:YES
                                  queryParameters:[OCMArg any]
                                       completion:[OCMArg any]]);

    PNConfiguration *newConfig = [self.client.configuration copy];
    newConfig.authKey = @"new-auth-token";

    XCTestExpectation *completionExpectation = [self expectationWithDescription:@"copyWithConfiguration: should complete"];

    // Set up transport that will succeed for the new client's subscribe.
    PNURLSessionTransport *transport = [PNURLSessionTransport new];
    PNTransportConfiguration *transportConfig = [PNTransportConfiguration new];
    transportConfig.maximumConnections = 1;
    [transport setupWithConfiguration:transportConfig];

    NSURLSessionConfiguration *sessionConfig = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    sessionConfig.protocolClasses = @[[PNSlowSubscribeProtocol class]];
    NSOperationQueue *opQueue = [NSOperationQueue new];
    opQueue.maxConcurrentOperationCount = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:sessionConfig delegate:nil delegateQueue:opQueue];
    [transport setValue:session forKey:@"session"];

    [self.client copyWithConfiguration:newConfig completion:^(PubNub *client) {
        client.subscriptionNetwork = transport;
        [self trackLiveClient:client transport:transport];
        [completionExpectation fulfill];
    }];

    // Complete the new client's subscribe request so the completion fires.
    [self waitForCondition:^BOOL {
        return [PNSlowSubscribeProtocol pendingCount] > 0;
    } withTimeout:3.0 description:@"New client's subscribe request should be in-flight"];
    [PNSlowSubscribeProtocol completeAllPendingWithSuccess];

    [self waitForExpectationsWithTimeout:1.0 handler:nil];

    OCMVerifyAll(clientMock);
}

/// Verify that `copyWithConfiguration:completion:` **does** trigger an unsubscribe when `userID` changes.
///
/// A user identity change means the server-side presence state (join/leave) is tied to the old identity.
/// The old client must send a leave so presence accurately reflects that the old user departed, before the new client
/// subscribes under the new identity.
- (void)testCopyWithConfigurationUnsubscribesWhenUserIDChanges {
    [self.client.subscriberManager addChannels:@[@"test-channel"]];
    self.client.subscriberManager.currentState = PNTestConnectedSubscriberState;

    __block BOOL unsubscribeCalled = NO;
    id clientMock = [self mockForObject:self.client];

    OCMStub([clientMock unsubscribeFromChannels:[OCMArg any]
                                         groups:[OCMArg any]
                                   withPresence:YES
                                queryParameters:[OCMArg any]
                                     completion:([OCMArg invokeBlockWithArgs:[NSNull null], nil])])
        .andDo(^(__unused NSInvocation *invocation) {
            unsubscribeCalled = YES;
        });

    PNConfiguration *newConfig = [self.client.configuration copy];
    newConfig.userID = @"different-user-id";

    XCTestExpectation *completionExpectation = [self expectationWithDescription:@"copyWithConfiguration: should complete"];

    // Set up transport that will intercept the new client's subscribe.
    PNURLSessionTransport *transport = [PNURLSessionTransport new];
    PNTransportConfiguration *transportConfig = [PNTransportConfiguration new];
    transportConfig.maximumConnections = 1;
    [transport setupWithConfiguration:transportConfig];

    NSURLSessionConfiguration *sessionConfig = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    sessionConfig.protocolClasses = @[[PNSlowSubscribeProtocol class]];
    NSOperationQueue *opQueue = [NSOperationQueue new];
    opQueue.maxConcurrentOperationCount = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:sessionConfig delegate:nil delegateQueue:opQueue];
    [transport setValue:session forKey:@"session"];

    [self.client copyWithConfiguration:newConfig completion:^(PubNub *client) {
        client.subscriptionNetwork = transport;
        [self trackLiveClient:client transport:transport];
        [completionExpectation fulfill];
    }];

    // Complete the new client's subscribe request.
    [self waitForCondition:^BOOL {
        return [PNSlowSubscribeProtocol pendingCount] > 0;
    } withTimeout:3.0 description:@"New client's subscribe request should be in-flight"];
    [PNSlowSubscribeProtocol completeAllPendingWithSuccess];

    [self waitForExpectationsWithTimeout:1.0 handler:nil];

    XCTAssertTrue(unsubscribeCalled,
                  @"copyWithConfiguration: should unsubscribe from old identity when userID changes");
}


#pragma mark - Tests :: Subscriber state after copyWithConfiguration (end-to-end)

/// Verify that a client copied from a `Connected` source stays `Connected` and reports a later failure of the subscribe
/// request.
///
/// ## Scenario:
/// 1. Source client is `Connected` with a non-zero time token.
/// 2. The new client inherits the source state (as `copyWithConfiguration:completion:` does) and restores the subscription:
///    a long-poll continuation with the inherited time token (non-initial subscribe), which does not change the
///    subscriber state by itself.
/// 3. The restore request succeeds and the loop sends the next request.
/// 4. The next request fails with a network error.
///
/// ## Expected:
/// The new subscriber is `Connected` (it was `Disconnected` before the fix) and listeners receive
/// `PNUnexpectedDisconnectCategory` (the `Disconnected -> DisconnectedUnexpectedly` transition is not allowed, so the
/// failure was silently dropped before the fix).
- (void)testCopyFromConnectedClientStaysConnectedAndReportsLaterSubscribeFailure {
    PubNub *newClient = [self copyOfClientInState:PNTestConnectedSubscriberState];

    XCTAssertEqual(newClient.subscriberManager.currentState, PNTestConnectedSubscriberState,
                   @"Copy of a connected client should start Connected");

    [newClient.subscriberManager continueSubscriptionCycleIfRequiredRestoringSubscription:YES completion:nil];

    // Complete the restore request.
    [self waitForCondition:^BOOL {
        return [PNSlowSubscribeProtocol pendingCount] > 0;
    } withTimeout:3.0 description:@"Restore subscribe request should be in-flight"];
    [PNSlowSubscribeProtocol completeAllPendingWithSuccess];

    XCTAssertEqual(newClient.subscriberManager.currentState, PNTestConnectedSubscriberState,
                   @"Copy of a connected client should stay Connected after the restore response");

    XCTestExpectation *unexpectedDisconnectExpectation =
        [self expectationWithDescription:@"Should receive PNUnexpectedDisconnectCategory"];
    unexpectedDisconnectExpectation.assertForOverFulfill = YES;
    [self addStatusHandlerForClient:newClient withBlock:^(PubNub *client, PNSubscribeStatus *status, BOOL *remove) {
        if (status.category == PNUnexpectedDisconnectCategory) {
            *remove = YES;
            [unexpectedDisconnectExpectation fulfill];
        }
    }];

    // The subscribe loop continues with the next long-poll request. Fail it.
    [self waitForCondition:^BOOL {
        return [PNSlowSubscribeProtocol pendingCount] > 0;
    } withTimeout:3.0 description:@"Next long-poll request should be in-flight"];
    NSError *networkError = [NSError errorWithDomain:NSURLErrorDomain
                                                code:NSURLErrorNetworkConnectionLost
                                            userInfo:nil];
    [PNSlowSubscribeProtocol completeAllPendingWithError:networkError];

    [self waitForExpectations:@[unexpectedDisconnectExpectation] timeout:5.0];
}

/// Verify that a copy of a client whose subscribe loop was stopped by a 403 reaches `Connected` once the restore request
/// succeeds.
///
/// The source keeps a non-zero time token after `403`. A non-initial restore would resume polling but never leave the
/// inherited `Disconnected` state. The restore must be an initial subscribe (time token reset, catch-up through the last
/// time token) so the response moves the subscriber to `Connected`.
- (void)testCopyAfterAccessDeniedReachesConnected {
    [self verifyCopyOfClientInState:PNTestAccessRightsErrorSubscriberState reachesConnected:@"AccessRights"];
}

/// Verify that a copy of a client whose subscribe loop was stopped by an unexpected disconnect (for example timeout) reaches
/// `Connected` once the restore request succeeds.
- (void)testCopyAfterUnexpectedDisconnectReachesConnected {
    [self verifyCopyOfClientInState:PNTestDisconnectedUnexpectedlySubscriberState
                   reachesConnected:@"DisconnectedUnexpectedly"];
}

/// Copy a client which is in `sourceState` with a non-zero time token, restore the subscription and verify that the new
/// subscriber becomes `Connected` after the restore request succeeds.
- (void)verifyCopyOfClientInState:(NSUInteger)sourceState reachesConnected:(NSString *)stateName {
    PubNub *newClient = [self copyOfClientInState:sourceState];

    [newClient.subscriberManager continueSubscriptionCycleIfRequiredRestoringSubscription:YES completion:nil];

    [self waitForCondition:^BOOL {
        return [PNSlowSubscribeProtocol pendingCount] > 0;
    } withTimeout:3.0 description:@"Restore subscribe request should be in-flight"];
    [PNSlowSubscribeProtocol completeAllPendingWithSuccess];

    [self waitForCondition:^BOOL {
        return newClient.subscriberManager.currentState == PNTestConnectedSubscriberState;
    } withTimeout:3.0 description:[NSString stringWithFormat:@"Copy of %@ client should become Connected", stateName]];
}

/// Create a new client the way `copyWithConfiguration:completion:` does (inherit subscriber state and listeners) from
/// `self.client` which has a channel, a non-zero time token and is in `sourceState`. The new client uses a transport
/// which holds subscribe requests (see `PNSlowSubscribeProtocol`) and has request retry disabled.
- (PubNub *)copyOfClientInState:(NSUInteger)sourceState {
    PNSubscriber *source = self.client.subscriberManager;
    [source addChannels:@[@"test-channel"]];
    source.currentState = sourceState;
    source.currentTimeToken = @17000000000000000;
    [self drainSubscriberState:source];

    PNConfiguration *newConfig = [self.client.configuration copy];
    // Retry would delay a failure report by minutes.
    newConfig.requestRetry = nil;
    PubNub *newClient = [PubNub clientWithConfiguration:newConfig callbackQueue:dispatch_get_main_queue()];
    [newClient.subscriberManager inheritStateFromSubscriber:source];
    [newClient.listenersManager inheritStateFromListener:self.client.listenersManager];
    [newClient removeListener:(id <PNEventsListener>)self.client];

    PNURLSessionTransport *transport = [PNURLSessionTransport new];
    PNTransportConfiguration *transportConfig = [PNTransportConfiguration new];
    transportConfig.maximumConnections = 1;
    [transport setupWithConfiguration:transportConfig];

    NSURLSessionConfiguration *sessionConfig = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    sessionConfig.protocolClasses = @[[PNSlowSubscribeProtocol class]];
    NSOperationQueue *opQueue = [NSOperationQueue new];
    opQueue.maxConcurrentOperationCount = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:sessionConfig delegate:nil delegateQueue:opQueue];
    [transport setValue:session forKey:@"session"];
    newClient.subscriptionNetwork = transport;
    [self trackLiveClient:newClient transport:transport];

    return newClient;
}


#pragma mark - Helpers



/// Poll until `condition` returns YES or `timeout` elapses.
///
/// The subscribe request reaches `PNSlowSubscribeProtocol` through the `NSURLSession` delegate operation queue, which
/// runs on a background thread independent of this run loop. Each iteration runs the run loop briefly and then yields
/// the CPU with a short sleep so the tight polling loop does not starve that background queue. Starving it was the
/// cause of intermittent timeouts where `pendingCount` never became positive under machine load.
- (void)waitForCondition:(BOOL (^)(void))condition
             withTimeout:(NSTimeInterval)timeout
             description:(NSString *)description {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];

    while (!condition() && [deadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        // Yield so the URLSession delegate queue can make progress on a loaded machine.
        usleep(5000);
    }

    XCTAssertTrue(condition(), @"%@", description);
}

#pragma mark -


@end
