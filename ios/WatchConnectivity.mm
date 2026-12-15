#import "WatchConnectivity.h"
#import "FileTransferInfo.h"
#import "FileTransferEvent.h"
#import "util.h"

#import <WatchConnectivity/WCError.h>
#import <WatchConnectivity/WCSession.h>
#import <WatchConnectivity/WCSessionFile.h>
#import <WatchConnectivity/WCSessionUserInfoTransfer.h>
#import <React/RCTConvert.h>
#import <WatchConnectivitySpec/WatchConnectivitySpec.h>

@interface WatchConnectivity () <NativeWatchConnectivitySpec, WCSessionDelegate>
@end

static NSString *EVENT_FILE_TRANSFER = @"WatchFileTransfer";
static NSString *EVENT_WATCH_FILE_RECEIVED = @"WatchFileReceived";
static NSString *EVENT_WATCH_FILE_ERROR = @"WatchFileError";
static NSString *EVENT_RECEIVE_MESSAGE = @"WatchReceiveMessage";
static NSString *EVENT_RECEIVE_MESSAGE_DATA = @"WatchReceiveMessageData";
static NSString *EVENT_ACTIVATION_ERROR = @"WatchActivationError";
static NSString *EVENT_WATCH_REACHABILITY_CHANGED = @"WatchReachabilityChanged";
static NSString *EVENT_WATCH_USER_INFO_RECEIVED = @"WatchUserInfoReceived";
static NSString *EVENT_APPLICATION_CONTEXT_RECEIVED = @"WatchApplicationContextReceived";
static NSString *EVENT_SESSION_DID_DEACTIVATE = @"WatchSessionDidDeactivate";
static NSString *EVENT_SESSION_BECAME_INACTIVE = @"WatchSessionBecameInactive";
static NSString *EVENT_PAIR_STATUS_CHANGED = @"WatchPairStatusChanged";
static NSString *EVENT_INSTALL_STATUS_CHANGED = @"WatchInstallStatusChanged";
static NSString *EVENT_WATCH_USER_INFO_ERROR = @"WatchUserInfoError";
static NSString *EVENT_WATCH_APPLICATION_CONTEXT_ERROR = @"WatchApplicationContextError";

static WatchConnectivity *sharedInstance;

// JS maps the NSError code and domain to a stable WatchErrorCode.
static void rejectWithError(RCTPromiseRejectBlock reject, NSError *error) {
  reject([@(error.code) stringValue], error.localizedDescription, error);
}

// Events for a name JS is not listening to yet wait here. The cap stops events that the app never listens to
// (file progress, for example) from growing without limit.
static const NSUInteger MAX_PENDING_EVENTS = 1000;

// Event bodies are built from Apple's objects, which can be nil where the headers promise otherwise (WCSession
// hands a failed transfer's userInfo back as nil, for example). A nil in a dictionary literal throws, and nothing in
// the app can catch that on the session queue. A body is therefore built only once an event has a listener, and
// always through eventBody, which turns whatever is missing into null.
typedef NSDictionary<NSString *, id> *(^EventBodyBuilder)(void);

static NSDictionary<NSString *, id> *eventBody(EventBodyBuilder build) {
  NSDictionary<NSString *, id> *body = build();
  return body ?: @{};
}

@implementation WatchConnectivity {
  // WCSession calls its delegate on a background queue while JS calls the module on its method queue, so the event
  // buffer, the received queues and the reply handlers are only touched while holding this lock.
  NSObject *stateLock;
  NSMutableSet<NSString *> *observedEventNames;
  NSMutableArray<NSDictionary *> *pendingEvents;
  double lastUserInfoTimestamp;
}

+ (NSString *)moduleName
{
  return @"WatchConnectivity";
}

+ (BOOL)requiresMainQueueSetup {
  return YES;
}

+ (WatchConnectivity *)sharedInstance {
  return sharedInstance;
}

- (instancetype)init {
  sharedInstance = [super init];
  self.replyHandlers = [NSMutableDictionary new];
  self.fileTransfers = [NSMutableDictionary new];
  self.queuedFiles = [NSMutableDictionary new];
  self.queuedUserInfo = [NSMutableDictionary new];

  stateLock = [NSObject new];
  observedEventNames = [NSMutableSet set];
  pendingEvents = [NSMutableArray array];

  if ([WCSession isSupported]) {
    WCSession *session = [WCSession defaultSession];
    session.delegate = self;
    self.session = session;
    [self.session activateSession];
    [self.session addObserver:self forKeyPath:@"paired" options:NSKeyValueObservingOptionNew context:nil];
    [self.session addObserver:self forKeyPath:@"watchAppInstalled" options:NSKeyValueObservingOptionNew context:nil];
  }

  return sharedInstance;
}

- (NSArray<NSString *> *)supportedEvents {
  return @[
    EVENT_FILE_TRANSFER,
    EVENT_WATCH_FILE_RECEIVED,
    EVENT_WATCH_FILE_ERROR,
    EVENT_RECEIVE_MESSAGE,
    EVENT_RECEIVE_MESSAGE_DATA,
    EVENT_ACTIVATION_ERROR,
    EVENT_WATCH_REACHABILITY_CHANGED,
    EVENT_WATCH_USER_INFO_RECEIVED,
    EVENT_APPLICATION_CONTEXT_RECEIVED,
    EVENT_PAIR_STATUS_CHANGED,
    EVENT_INSTALL_STATUS_CHANGED,
    EVENT_SESSION_BECAME_INACTIVE,
    EVENT_SESSION_DID_DEACTIVATE,
    EVENT_WATCH_USER_INFO_ERROR,
    EVENT_WATCH_APPLICATION_CONTEXT_ERROR
  ];
}

// Hand JS only the buffered events of the name it now listens to. The rest keep waiting for their own listener,
// so a message received at launch is not lost to a reachability listener that subscribed first.
- (void)addListener:(NSString *)eventName {
  [super addListener:eventName];

  NSArray<NSDictionary *> *ready;
  @synchronized(stateLock) {
    [observedEventNames addObject:eventName];
    NSIndexSet *indexes = [pendingEvents indexesOfObjectsPassingTest:^BOOL(NSDictionary *event, NSUInteger idx, BOOL *stop) {
      return [event[@"name"] isEqualToString:eventName];
    }];
    ready = [pendingEvents objectsAtIndexes:indexes];
    [pendingEvents removeObjectsAtIndexes:indexes];
  }

  for (NSDictionary *event in ready) {
    EventBodyBuilder build = event[@"build"];
    [self sendEventWithName:event[@"name"] body:eventBody(build)];
  }
}

// JS only says how many listeners it removed, not for which events, so buffer everything again once none are left.
- (void)stopObserving {
  @synchronized(stateLock) {
    [observedEventNames removeAllObjects];
  }
}

- (void)dealloc {
  if ([WCSession isSupported]) {
    [self.session removeObserver:self forKeyPath:@"paired" context:nil];
    [self.session removeObserver:self forKeyPath:@"watchAppInstalled" context:nil];
  }
}

#pragma mark - TurboModule

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params
{
  return std::make_shared<facebook::react::NativeWatchConnectivitySpecJSI>(params);
}

#pragma mark - WCSessionDelegate

- (void)               session:(WCSession *)session
activationDidCompleteWithState:(WCSessionActivationState)activationState
                         error:(NSError *)error {
  if (error) {
    [self dispatchEventWithName:EVENT_ACTIVATION_ERROR body:^{ return @{@"error": dictionaryFromError(error)}; }];
    return;
  }

  // After a watch switch the session describes a different watch, so report its state afresh.
  [self dispatchEventWithName:EVENT_PAIR_STATUS_CHANGED body:^{ return @{@"paired": @(session.isPaired)}; }];
  [self dispatchEventWithName:EVENT_INSTALL_STATUS_CHANGED body:^{ return @{@"installed": @(session.isWatchAppInstalled)}; }];
  [self dispatchEventWithName:EVENT_WATCH_REACHABILITY_CHANGED body:^{ return @{@"reachability": @(session.reachable)}; }];
}

// Apple requires the iOS app to reactivate the session once the previous watch's callbacks have finished, so that
// the session serves the newly selected watch.
- (void)sessionDidDeactivate:(WCSession *)session {
  [self dispatchEventWithName:EVENT_SESSION_DID_DEACTIVATE body:^{ return @{}; }];
  [session activateSession];
}

- (void)sessionDidBecomeInactive:(WCSession *)session {
  [self dispatchEventWithName:EVENT_SESSION_BECAME_INACTIVE body:^{ return @{}; }];
}

#pragma mark - Support

- (NSNumber *)isSupported {
  return @([WCSession isSupported]);
}

// WCSession is nil where WatchConnectivity is unsupported (iPads). Messaging nil never calls back, so a send would
// leave its promise pending for ever.
- (BOOL)rejectIfUnsupported:(RCTPromiseRejectBlock)reject {
  if (self.session != nil) {
    return NO;
  }
  rejectWithError(reject, sessionNotSupportedError());
  return YES;
}

#pragma mark - Complications

- (void)transferCurrentComplicationUserInfo:(NSDictionary *)userInfo {
  [self.session transferCurrentComplicationUserInfo:userInfo];
}

- (void)getIsComplicationEnabled:(RCTPromiseResolveBlock)resolve
                          reject:(RCTPromiseRejectBlock)reject {
  resolve(@(self.session.isComplicationEnabled));
}

- (void)getRemainingComplicationUserInfoTransfers:(RCTPromiseResolveBlock)resolve
                                           reject:(RCTPromiseRejectBlock)reject {
  resolve(@(self.session.remainingComplicationUserInfoTransfers));
}

#pragma mark - Reachability

- (void)getReachability:(RCTPromiseResolveBlock)resolve
                 reject:(RCTPromiseRejectBlock)reject {
  resolve(@(self.session.reachable));
}

- (void)sessionReachabilityDidChange:(WCSession *)session {
  BOOL reachable = session.reachable;
  [self dispatchEventWithName:EVENT_WATCH_REACHABILITY_CHANGED body:^{ return @{@"reachability": @(reachable)}; }];
}

#pragma mark - isPaired

- (void)getIsPaired:(RCTPromiseResolveBlock)resolve
             reject:(RCTPromiseRejectBlock)reject {
  resolve(@(self.session.isPaired));
}

#pragma mark - isWatchAppInstalled

- (void)getIsWatchAppInstalled:(RCTPromiseResolveBlock)resolve
                        reject:(RCTPromiseRejectBlock)reject {
  resolve(@(self.session.isWatchAppInstalled));
}

#pragma mark - Messages

- (void)sendMessage:(NSDictionary *)message
            resolve:(RCTPromiseResolveBlock)resolve
             reject:(RCTPromiseRejectBlock)reject {
  if ([self rejectIfUnsupported:reject]) {
    return;
  }
  [self.session
      sendMessage:message
     replyHandler:^(NSDictionary<NSString *, id> *_Nonnull replyMessage) {
       resolve(replyMessage);
     }
     errorHandler:^(NSError *_Nonnull error) {
       rejectWithError(reject, error);
     }
  ];
}

- (void)replyToMessageWithId:(NSString *)messageId
                     message:(NSDictionary *)message {
  void (^replyHandler)(NSDictionary<NSString *, id> *_Nonnull);
  @synchronized(stateLock) {
    replyHandler = self.replyHandlers[messageId];
    [self.replyHandlers removeObjectForKey:messageId];
  }
  if (replyHandler != nil) {
    replyHandler(message);
  }
}

- (void)  session:(WCSession *)session
didReceiveMessage:(NSDictionary<NSString *, id> *)message {
  [self dispatchEventWithName:EVENT_RECEIVE_MESSAGE body:^{ return message; }];
}

- (void)  session:(WCSession *)session
didReceiveMessage:(NSDictionary<NSString *, id> *)message
     replyHandler:(void (^)(NSDictionary<NSString *, id> *_Nonnull))replyHandler {
  NSString *messageId = uuid();
  NSMutableDictionary *mutableMessage = [message mutableCopy];
  mutableMessage[@"id"] = messageId;
  @synchronized(stateLock) {
    self.replyHandlers[messageId] = replyHandler;
  }

  [self dispatchEventWithName:EVENT_RECEIVE_MESSAGE body:^{ return mutableMessage; }];
}

#pragma mark - Message Data

- (void)sendMessageData:(NSString *)str
               encoding:(double)encoding
                resolve:(RCTPromiseResolveBlock)resolve
                 reject:(RCTPromiseRejectBlock)reject {
  if ([self rejectIfUnsupported:reject]) {
    return;
  }
  NSData *data = [str dataUsingEncoding:(NSStringEncoding)[@(encoding) integerValue]];
  [self.session sendMessageData:data
                   replyHandler:^(NSData *_Nonnull replyMessageData) {
                     NSString *responseData = [replyMessageData base64EncodedStringWithOptions:0];
                     resolve(responseData);
                   }
                   errorHandler:^(NSError *_Nonnull error) {
                     rejectWithError(reject, error);
                   }];
}

- (void)      session:(WCSession *)session
didReceiveMessageData:(NSData *)messageData
         replyHandler:(void (^)(NSData *_Nonnull))replyHandler {
  [self dispatchEventWithName:EVENT_RECEIVE_MESSAGE_DATA body:^{ return @{@"data": nullify(messageData)}; }];
}

#pragma mark - Files

- (void)transferFile:(NSString *)url
            metaData:(NSDictionary *)metaData
             resolve:(RCTPromiseResolveBlock)resolve
              reject:(RCTPromiseRejectBlock)reject {
  if ([self rejectIfUnsupported:reject]) {
    return;
  }
  double startTime = jsTimestamp();

  NSMutableDictionary *mutableMetaData;
  if (metaData) {
    mutableMetaData = [metaData mutableCopy];
  } else {
    mutableMetaData = [NSMutableDictionary new];
  }
  NSString *transferId = uuid();
  mutableMetaData[@"id"] = transferId;
  WCSessionFileTransfer *transfer = [self.session transferFile:[NSURL URLWithString:url] metadata:mutableMetaData];

  [self initialiseTransferInfoWithURL:url metaData:metaData startTime:startTime id:transferId transfer:transfer];

  FileTransferEvent *event = [self getFileTransferEvent:transfer];

  [self dispatchEventWithName:EVENT_FILE_TRANSFER body:^{ return [event serializeWithEventType:FILE_EVENT_STARTED]; }];

  resolve(transferId);
}

- (void)initialiseTransferInfoWithURL:(NSString *)url metaData:(NSDictionary *)metaData startTime:(double)startTime id:(NSString *)transferId transfer:(WCSessionFileTransfer *)transfer {
  FileTransferInfo *info = [FileTransferInfo new];

  info.transfer = transfer;
  info.id = transferId;
  info.uri = url;
  info.metaData = metaData;
  info.startTime = @(startTime);

  self.fileTransfers[transferId] = info;

  [self observeTransferProgress:transfer];
}

- (void)observeTransferProgress:(WCSessionFileTransfer *)transfer {
  [transfer addObserver:self forKeyPath:@"progress.fractionCompleted" options:NSKeyValueObservingOptionNew context:nil];
  [transfer addObserver:self forKeyPath:@"progress.completedUnitCount" options:NSKeyValueObservingOptionNew context:nil];
  [transfer addObserver:self forKeyPath:@"progress.estimatedTimeRemaining" options:NSKeyValueObservingOptionNew context:nil];
  [transfer addObserver:self forKeyPath:@"progress.throughput" options:NSKeyValueObservingOptionNew context:nil];
}

- (void)getFileTransfers:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject {
  NSMutableDictionary *transfers = self.fileTransfers;
  NSMutableDictionary *payload = [NSMutableDictionary new];

  for (NSString *transferId in transfers) {
    FileTransferInfo *transferInfo = transfers[transferId];
    WCSessionFileTransfer *fileTransfer = transferInfo.transfer;
    FileTransferEvent *event = [self getFileTransferEvent:fileTransfer];
    payload[transferId] = [event serialize];
  }

  resolve(payload);
}

- (void)getQueuedFiles:(RCTPromiseResolveBlock)resolve
                reject:(RCTPromiseRejectBlock)reject {
  NSDictionary *queued;
  @synchronized(stateLock) {
    queued = [self.queuedFiles copy];
    [self.queuedFiles removeAllObjects];
  }
  resolve(queued);
}

- (void)clearFilesQueue:(RCTPromiseResolveBlock)resolve
                 reject:(RCTPromiseRejectBlock)reject {
  @synchronized(stateLock) {
    [self.queuedFiles removeAllObjects];
  }
  resolve([NSNull null]);
}

- (void)dequeueFile:(NSArray<NSString *> *)ids {
  NSDictionary *remaining;
  @synchronized(stateLock) {
    [self.queuedFiles removeObjectsForKeys:ids ?: @[]];
    remaining = [self.queuedFiles copy];
  }

  if (!ids || !ids.count) {
    [self dispatchEventWithName:EVENT_WATCH_FILE_RECEIVED body:^{ return remaining; }];
  }
}

- (FileTransferEvent *)getFileTransferEvent:(WCSessionFileTransfer *)transfer {
  NSString *transferUuid = transfer.file.metadata[@"id"];

  FileTransferInfo *transferInfo = self.fileTransfers[transferUuid];

  NSNumber *_Nonnull completedUnitCount = @(transfer.progress.completedUnitCount);
  NSNumber *estimatedTimeRemaining = transfer.progress.estimatedTimeRemaining;
  NSNumber *_Nonnull fractionCompleted = @(transfer.progress.fractionCompleted);
  NSNumber *throughput = transfer.progress.throughput;
  NSNumber *_Nonnull totalUnitCount = @(transfer.progress.totalUnitCount);

  FileTransferEvent *event = [[FileTransferEvent alloc] initWithTransferInfo:transferInfo];

  event.bytesTransferred = completedUnitCount;
  event.estimatedTimeRemaining = estimatedTimeRemaining;
  event.id = transferUuid;
  event.fractionCompleted = fractionCompleted;
  event.throughput = throughput;
  event.bytesTotal = totalUnitCount;

  return event;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey, id> *)change context:(void *)context {
  if ([keyPath hasPrefix:@"progress"]) {
    WCSessionFileTransfer *transfer = object;
    [self dispatchEventWithName:EVENT_FILE_TRANSFER body:^{
      return [[self getFileTransferEvent:transfer] serializeWithEventType:FILE_EVENT_PROGRESS];
    }];
  } else if ([keyPath isEqualToString:@"paired"]) {
    [self dispatchEventWithName:EVENT_PAIR_STATUS_CHANGED body:^{ return @{@"paired": nullify(change[NSKeyValueChangeNewKey])}; }];
  } else if ([keyPath isEqualToString:@"watchAppInstalled"]) {
    [self dispatchEventWithName:EVENT_INSTALL_STATUS_CHANGED body:^{ return @{@"installed": nullify(change[NSKeyValueChangeNewKey])}; }];
  }
}

- (void)session:(WCSession *)session didReceiveFile:(WCSessionFile *)file {
  NSFileManager *fileManager = NSFileManager.defaultManager;
  NSURL *directoryURL = [[fileManager URLsForDirectory:NSDocumentDirectory
                                             inDomains:NSUserDomainMask][0] URLByAppendingPathComponent:@"FilesReceived"];
  if (![fileManager fileExistsAtPath:directoryURL.path]) {
    [fileManager createDirectoryAtURL:directoryURL withIntermediateDirectories:YES attributes:nil error:nil];
  }

  NSURL *destinationURL = [directoryURL URLByAppendingPathComponent:file.fileURL.lastPathComponent];
  NSError *error;
  [fileManager copyItemAtPath:file.fileURL.path
                       toPath:destinationURL.path
                        error:&error];

  NSNumber *timestamp = @(jsTimestamp());
  NSString *fileId = [timestamp stringValue];

  NSDictionary *fileInfo = @{
    @"id": fileId,
    @"timestamp": timestamp,
    @"url": destinationURL.absoluteString,
    @"metadata": nullify(file.metadata)
  };

  if (error) {
    NSLog(@"Copying received file error: %@ %@", error, error.userInfo);
    [self dispatchEventWithName:EVENT_WATCH_FILE_ERROR body:^{ return @{@"fileInfo": fileInfo, @"error": dictionaryFromError(error)}; }];
    return;
  }

  @synchronized(stateLock) {
    self.queuedFiles[fileId] = fileInfo;
  }
  [self dispatchEventWithName:EVENT_WATCH_FILE_RECEIVED body:^{ return fileInfo; }];
}

- (void)      session:(WCSession *)session
didFinishFileTransfer:(WCSessionFileTransfer *)fileTransfer
                error:(NSError *)error {
  double endTime = jsTimestamp();

  WCSessionFile *file = fileTransfer.file;
  NSDictionary<NSString *, id> *metadata = file.metadata;
  NSString *transferId = metadata[@"id"];
  if (transferId) {
    FileTransferInfo *transferInfo = self.fileTransfers[transferId];

    transferInfo.endTime = @(endTime);

    if (transferInfo) {
      if (error) {
        transferInfo.error = error;
        FileTransferEvent *event = [self getFileTransferEvent:fileTransfer];
        [self dispatchEventWithName:EVENT_FILE_TRANSFER
                               body:^{ return [event serializeWithEventType:FILE_EVENT_ERROR]; }];
      } else {
        FileTransferEvent *event = [self getFileTransferEvent:fileTransfer];
        [self dispatchEventWithName:EVENT_FILE_TRANSFER body:^{ return [event serializeWithEventType:FILE_EVENT_FINISHED]; }];
      }

      WCSessionFileTransfer *transfer = transferInfo.transfer;
      [transfer removeObserver:self forKeyPath:@"progress.fractionCompleted"];
      [transfer removeObserver:self forKeyPath:@"progress.completedUnitCount"];
      [transfer removeObserver:self forKeyPath:@"progress.estimatedTimeRemaining"];
      [transfer removeObserver:self forKeyPath:@"progress.throughput"];
    }
  }
}

#pragma mark - Context

- (void)updateApplicationContext:(NSDictionary *)context
                         resolve:(RCTPromiseResolveBlock)resolve
                          reject:(RCTPromiseRejectBlock)reject {
  if ([self rejectIfUnsupported:reject]) {
    return;
  }
  NSError *error = nil;
  BOOL isUpdated = [self.session updateApplicationContext:context error:&error];
  if (!isUpdated || error) {
    NSError *failure = error ?: [NSError errorWithDomain:WCErrorDomain code:WCErrorCodeGenericError userInfo:nil];
    NSLog(@"Application context update error: %@ %@", failure, [failure userInfo]);
    [self dispatchEventWithName:EVENT_WATCH_APPLICATION_CONTEXT_ERROR body:^{ return @{@"context": nullify(context), @"error": dictionaryFromError(failure)}; }];
    rejectWithError(reject, failure);
    return;
  }
  resolve(nil);
}

- (void)getApplicationContext:(RCTPromiseResolveBlock)resolve
                       reject:(RCTPromiseRejectBlock)reject {
  NSDictionary<NSString *, id> *applicationContext = self.session.applicationContext;
  resolve(applicationContext.count ? applicationContext : [NSNull null]);
}

- (void)getReceivedApplicationContext:(RCTPromiseResolveBlock)resolve
                               reject:(RCTPromiseRejectBlock)reject {
  NSDictionary<NSString *, id> *receivedApplicationContext = self.session.receivedApplicationContext;
  resolve(receivedApplicationContext.count ? receivedApplicationContext : [NSNull null]);
}

// Only report the context. Writing it back with updateApplicationContext would send the watch's own context back
// to it and overwrite the context this phone sends.
- (void)             session:(WCSession *)session
didReceiveApplicationContext:(NSDictionary<NSString *, id> *)applicationContext {
  [self dispatchEventWithName:EVENT_APPLICATION_CONTEXT_RECEIVED body:^{ return applicationContext; }];
}

#pragma mark - User Info

- (void)getQueuedUserInfo:(RCTPromiseResolveBlock)resolve
                   reject:(RCTPromiseRejectBlock)reject {
  NSDictionary *queued;
  @synchronized(stateLock) {
    queued = [self.queuedUserInfo copy];
    [self.queuedUserInfo removeAllObjects];
  }
  resolve(queued);
}

- (void)transferUserInfo:(NSDictionary *)userInfo {
  [self.session transferUserInfo:userInfo];
}

- (void)clearUserInfoQueue:(RCTPromiseResolveBlock)resolve
                    reject:(RCTPromiseRejectBlock)reject {
  @synchronized(stateLock) {
    [self.queuedUserInfo removeAllObjects];
  }
  resolve([NSNull null]);
}

- (void)dequeueUserInfo:(NSArray<NSString *> *)ids {
  NSDictionary *remaining;
  @synchronized(stateLock) {
    [self.queuedUserInfo removeObjectsForKeys:ids ?: @[]];
    remaining = [self.queuedUserInfo copy];
  }

  if (!ids || !ids.count) {
    [self dispatchEventWithName:EVENT_WATCH_USER_INFO_RECEIVED body:^{ return remaining; }];
  }
}

- (void)session:(WCSession *)session didFinishUserInfoTransfer:(WCSessionUserInfoTransfer *)userInfoTransfer error:(NSError *)error {
  if (error) {
    NSLog(@"User info transfer error: %@ %@", error, [error userInfo]);
    [self dispatchEventWithName:EVENT_WATCH_USER_INFO_ERROR body:^{ return @{@"userInfo": nullify(userInfoTransfer.userInfo), @"error": dictionaryFromError(error)}; }];
  }
}

- (double)userInfoReceiveTimestamp {
  return jsTimestamp();
}

- (void)   session:(WCSession *)session
didReceiveUserInfo:(NSDictionary<NSString *, id> *)userInfo {
  double ts;
  NSString *timestamp;
  @synchronized(stateLock) {
    // The timestamp is the item's id, so one received in the same millisecond as the last takes the next one.
    ts = MAX([self userInfoReceiveTimestamp], lastUserInfoTimestamp + 1);
    lastUserInfoTimestamp = ts;
    timestamp = [@(ts) stringValue];
    self.queuedUserInfo[timestamp] = userInfo;
  }
  [self dispatchEventWithName:EVENT_WATCH_USER_INFO_RECEIVED body:^{ return @{@"userInfo": nullify(userInfo), @"timestamp": @(ts), @"id": timestamp}; }];
}

#pragma mark - Events

- (void)dispatchEventWithName:(NSString *)name
                         body:(EventBodyBuilder)build {
  @synchronized(stateLock) {
    if (![observedEventNames containsObject:name]) {
      [pendingEvents addObject:@{@"name": name, @"build": [build copy]}];
      if (pendingEvents.count > MAX_PENDING_EVENTS) {
        [pendingEvents removeObjectAtIndex:0];
      }
      return;
    }
  }
  [self sendEventWithName:name body:eventBody(build)];
}

@end
