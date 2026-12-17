//
//  PluginODR.mm
//
//  Copyright (c) 2016 Corona Labs. All rights reserved.
//

#import "PluginODR.h"

#include "CoronaRuntime.h"
#include "CoronaEvent.h"

#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>

#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

// ----------------------------------------------------------------------------
// The self-check (odr.verify): every file a pack's list names, looked at on disk off the main thread.

// the sha256 of no bytes: a listed file with this hash is empty in the build too
static NSString *const kEmptySha256 = @"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

// Solar2D compiles .lua into resource.car, so a pack's .lua files are never on disk
static BOOL IsCompiled( NSString *path )
{
	return [path hasSuffix:@".lua"];
}

// Xcode leaves hidden files out of an ODR asset pack: a path with a part that starts with a dot is never on disk
static BOOL IsHidden( NSString *path )
{
	return [path hasPrefix:@"."] || [path rangeOfString:@"/."].location != NSNotFound;
}

// the sha256 of the file at path in lowercase hex, or nil when it cannot be read
static NSString *Sha256Of( NSString *path )
{
	int fd = open( path.fileSystemRepresentation, O_RDONLY );
	if ( fd < 0 ) { return nil; }
	CC_SHA256_CTX context;
	CC_SHA256_Init( &context );
	static const size_t kChunk = 262144;
	char *chunk = (char *)malloc( kChunk );
	BOOL failed = ( chunk == NULL );
	while ( ! failed ) {
		ssize_t count = read( fd, chunk, kChunk );
		if ( count < 0 && errno == EINTR ) { continue; }
		if ( count < 0 ) { failed = YES; break; }
		if ( count == 0 ) { break; }
		CC_SHA256_Update( &context, chunk, (CC_LONG)count );
	}
	free( chunk );
	close( fd );
	unsigned char digest[CC_SHA256_DIGEST_LENGTH];
	CC_SHA256_Final( digest, &context );
	if ( failed ) { return nil; }
	NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
	for ( int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++ ) { [hex appendFormat:@"%02x", digest[i]]; }
	return hex;
}

static double MsSince( CFAbsoluteTime start )
{
	return ( CFAbsoluteTimeGetCurrent() - start ) * 1000.0;
}

// The pack's folder on disk: where NSBundle finds its marker (a path relative to the app's root), minus that path.
// nil when the marker is not found or not where its path says, with *markerFound set to what NSBundle answered.
static NSString *PackRoot( NSString *marker, NSString **markerFound )
{
	NSBundle *bundle = [NSBundle mainBundle];
	NSString *folder = [marker stringByDeletingLastPathComponent];
	NSString *found = [bundle pathForResource:marker.lastPathComponent ofType:nil
		inDirectory:( folder.length ? folder : nil )];
	if ( ! found ) { found = [bundle pathForResource:marker ofType:nil]; }
	*markerFound = found;
	NSString *suffix = [@"/" stringByAppendingString:marker];
	if ( ! found || ! [found hasSuffix:suffix] ) { return nil; }
	return [found substringToIndex:found.length - suffix.length];
}

// Checks every file the list at listPath names (lines `path NUL sha256hex LF`, paths relative to the app's root)
// under the root the marker gives: missing, empty when the build's is not, and with hash a sha256 that differs.
// Keeps at most limit names of each kind. Runs off the main thread.
static NSDictionary *VerifyPack( NSString *marker, NSString *listPath, BOOL hash, NSUInteger limit )
{
	CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
	NSMutableDictionary *result = [NSMutableDictionary dictionary];
	result[@"hashed"] = @( hash );

	NSString *markerFound = nil;
	NSString *root = PackRoot( marker, &markerFound );
	result[@"lookupMs"] = @( MsSince( start ) );
	if ( markerFound ) { result[@"markerFound"] = markerFound; }
	if ( ! root ) {
		result[@"outcome"] = @"noRoot";
		result[@"ms"] = @( MsSince( start ) );
		return result;
	}
	result[@"root"] = root;

	NSData *list = [NSData dataWithContentsOfFile:listPath];
	if ( ! list ) {
		result[@"outcome"] = @"noList";
		result[@"ms"] = @( MsSince( start ) );
		return result;
	}

	NSMutableArray *missing = [NSMutableArray array];
	NSMutableArray *empty = [NSMutableArray array];
	NSMutableArray *mismatch = [NSMutableArray array];
	NSUInteger missingCount = 0, emptyCount = 0, mismatchCount = 0, checked = 0, skipped = 0, malformed = 0;
	long long bytes = 0;

	const char *data = (const char *)list.bytes;
	NSUInteger length = list.length, lineStart = 0;
	while ( lineStart < length ) {
		const char *lineEnd = (const char *)memchr( data + lineStart, '\n', length - lineStart );
		NSUInteger end = lineEnd ? (NSUInteger)( lineEnd - data ) : length;
		const char *nul = (const char *)memchr( data + lineStart, '\0', end - lineStart );
		if ( ! nul ) {
			if ( end > lineStart ) { malformed++; }
			lineStart = end + 1;
			continue;
		}
		NSUInteger pathEnd = (NSUInteger)( nul - data );
		NSString *path = [[[NSString alloc] initWithBytes:data + lineStart length:pathEnd - lineStart
			encoding:NSUTF8StringEncoding] autorelease];
		NSString *expected = [[[NSString alloc] initWithBytes:nul + 1 length:end - pathEnd - 1
			encoding:NSASCIIStringEncoding] autorelease];
		lineStart = end + 1;
		if ( ! path || ! expected ) { malformed++; continue; }
		if ( IsCompiled( path ) || IsHidden( path ) ) { skipped++; continue; }

		checked++;
		NSString *file = [root stringByAppendingPathComponent:path];
		struct stat info;
		if ( stat( file.fileSystemRepresentation, &info ) != 0 ) {
			missingCount++;
			if ( missing.count < limit ) { [missing addObject:path]; }
			continue;
		}
		bytes += info.st_size;
		if ( info.st_size == 0 && ! [expected isEqualToString:kEmptySha256] ) {
			emptyCount++;
			if ( empty.count < limit ) { [empty addObject:path]; }
			continue;
		}
		if ( hash ) {
			@autoreleasepool {
				NSString *actual = Sha256Of( file );
				if ( ! [expected isEqualToString:actual] ) {
					mismatchCount++;
					if ( mismatch.count < limit ) { [mismatch addObject:path]; }
				}
			}
		}
	}

	result[@"outcome"] = ( missingCount + emptyCount + mismatchCount ) ? @"problems" : @"ok";
	result[@"checked"] = @( checked );
	result[@"skipped"] = @( skipped );
	result[@"malformed"] = @( malformed );
	result[@"bytes"] = @( bytes );
	result[@"missingCount"] = @( missingCount );
	result[@"emptyCount"] = @( emptyCount );
	result[@"mismatchCount"] = @( mismatchCount );
	result[@"missing"] = missing;
	result[@"empty"] = empty;
	result[@"mismatch"] = mismatch;
	result[@"ms"] = @( MsSince( start ) );
	return result;
}

// ----------------------------------------------------------------------------

class PluginODR;

@interface BundleRequestWrapper : NSObject

@property (retain) NSBundleResourceRequest* request;
@property (assign) BOOL requestSucceeded;
@property (assign) CoronaLuaRef instanceCallback;
@property (assign) lua_State* L;


-(void)performRequestWithTag:(NSString*)tag download:(BOOL)download andInstanceCallback:(CoronaLuaRef)callback withLibrary:(PluginODR*)library;

@end



@interface LowDiskSpaceWatcher : NSObject {
	PluginODR *library;
}

- (instancetype)initWithLibrary:(PluginODR*)_library;
-(void)lowDiskSpaceWithNote:(NSNotification*)note;

@end


class PluginODR
{
	public:
		typedef PluginODR Self;

	public:
		static const char kName[];
		static const char kEvent[];

	protected:
		PluginODR();
		~PluginODR();

	public:
		CoronaLuaRef GetListener() const { return fListener; }
		lua_State* GetLua() const { return fL; }

	public:
		static int Open( lua_State *L );

	protected:
		static int Finalizer( lua_State *L );

	public:
		static Self *ToLibrary( lua_State *L );

	public:
		static int setEventListener( lua_State *L );
	
		static int request( lua_State *L );
		static int release( lua_State *L );

		static int progress( lua_State *L );
		static int pause( lua_State *L );
		static int resume( lua_State *L );
		static int cancel( lua_State *L );
	
		static int getDownloadPriority( lua_State *L );
		static int setDownloadPriority( lua_State *L );
	
		static int getPreservationPriority( lua_State *L );
		static int setPreservationPriority( lua_State *L );
	
		static int path( lua_State *L );

		static int verify( lua_State *L );

	public:
		void DispatchLowDiskWarning();
		void DispatchVerify(NSString *tag, NSDictionary *result, CoronaLuaRef listener);
		void DispatchResourceAvailable(NSString *tag, bool available, NSError* error, CoronaLuaRef instanceCallback);
	
	private:
        static void PushResourceAvailableEvent(lua_State *L, NSString *tag, bool available, NSError* error);

	
		lua_State *fL;
		NSMutableDictionary<NSString*, BundleRequestWrapper*> *fRequests;
		CoronaLuaRef fListener;
		LowDiskSpaceWatcher *fLowDiskSpaceWatcher;
};


@implementation LowDiskSpaceWatcher

- (instancetype)initWithLibrary:(PluginODR*)_library
{
	self = [super init];
	if (self) {
		library = _library;
	}
	return self;
}

-(void)lowDiskSpaceWithNote:(NSNotification *)note
{
	[[NSOperationQueue mainQueue] addOperationWithBlock:^{
		library->DispatchLowDiskWarning();
	}];
}

@end


@implementation BundleRequestWrapper

@synthesize request;
@synthesize requestSucceeded;
@synthesize instanceCallback;
@synthesize L;

-(void)dealloc
{
	if (instanceCallback)
	{
		CoronaLuaDeleteRef(self.L, instanceCallback);
		self.instanceCallback = 0;
	}
	self.request = nil;
	[super dealloc];
}

-(void)performRequestWithTag:(NSString *)tag download:(BOOL)download andInstanceCallback:(CoronaLuaRef)callback withLibrary:(PluginODR *)library
{
	
	if(self.instanceCallback)
	{
		CoronaLuaDeleteRef( library->GetLua(), self.instanceCallback );
	}
	if (callback)
	{
		self.L = library->GetLua();
		self.instanceCallback = callback;
	}
	
	if(!request)
	{
		NSBundleResourceRequest *_req = [[NSBundleResourceRequest alloc] initWithTags:[NSSet setWithObject:tag]];
		self.request = _req;
		[_req release];
	}

	// Do not call conditionallyBeginAccessing on a request that already
	// succeeded beginAccessing. That completion often never fires, so
	// post-download verify hangs (Lua: odr.request check with no odr.event).
	// After release() the request is nil and requestSucceeded is NO, so the
	// next check asks Apple again (the old sticky-ready bug).
	if (!download && requestSucceeded)
	{
		NSLog(@"[ODR] check skip, already accessing tag=%@", tag);
		library->DispatchResourceAvailable(tag, true, nil, self.instanceCallback);
		return;
	}

	if (download)
	{
		NSLog(@"[ODR] beginAccessing tag=%@", tag);
		[self.request beginAccessingResourcesWithCompletionHandler:^(NSError *error) {
			[[NSOperationQueue mainQueue] addOperationWithBlock:^{
				NSLog(@"[ODR] beginAccessing done tag=%@ ok=%d domain=%@ code=%ld desc=%@",
					tag,
					error == nil,
					error.domain,
					(long)error.code,
					error.localizedDescription);
				requestSucceeded = (error == nil);
				library->DispatchResourceAvailable(self.request.tags.anyObject, requestSucceeded, error, self.instanceCallback);
			}];
		}];
	}
	else
	{
		NSLog(@"[ODR] conditionallyBegin tag=%@", tag);
		[self.request conditionallyBeginAccessingResourcesWithCompletionHandler:^(BOOL resourcesAvailable) {
			[[NSOperationQueue mainQueue] addOperationWithBlock:^{
				NSLog(@"[ODR] conditionallyBegin done tag=%@ available=%d", tag, resourcesAvailable);
				requestSucceeded = resourcesAvailable;
				library->DispatchResourceAvailable(self.request.tags.anyObject, requestSucceeded, nil, self.instanceCallback);
			}];
		}];
	}
}

@end


// ----------------------------------------------------------------------------

// This corresponds to the name of the library, e.g. [Lua] require "plugin.onDemandResources"
const char PluginODR::kName[] = "plugin.onDemandResources";

// This corresponds to the event name, e.g. [Lua] event.name
const char PluginODR::kEvent[] = "OnDemandResourcesEvent";

PluginODR::PluginODR()
: fListener( NULL )
, fRequests( nil )
, fLowDiskSpaceWatcher( nil )
, fL( NULL )
{
}

PluginODR::~PluginODR()
{
	CoronaLuaDeleteRef( fL, GetListener() );
	[fRequests release];
	if (fLowDiskSpaceWatcher)
	{
		[[NSNotificationCenter defaultCenter] removeObserver:fLowDiskSpaceWatcher];
		[fLowDiskSpaceWatcher release];
	}
	
}

int
PluginODR::Open( lua_State *L )
{
	// Register __gc callback
	const char kMetatableName[] = __FILE__; // Globally unique string to prevent collision
	CoronaLuaInitializeGCMetatable( L, kMetatableName, Finalizer );

	// Functions in library
	const luaL_Reg kVTable[] =
	{
		{"setEventListener", setEventListener},
		{"request", request},
		{"progress", progress},
		{"pause", pause},
		{"resume", resume},
		{"cancel", cancel},
		{"getDownloadPriority", getDownloadPriority},
		{"setDownloadPriority", setDownloadPriority},
		{"getPreservationPriority", getPreservationPriority},
		{"setPreservationPriority", setPreservationPriority},
		{"release", release },
		
		{"path", path},
		{"verify", verify},

		{ NULL, NULL }
	};

	// Set library as upvalue for each library function
	Self *library = new Self;
	library->fL = L;
	CoronaLuaPushUserdata( L, library, kMetatableName );

	luaL_openlib( L, kName, kVTable, 1 ); // leave "library" on top of stack

	return 1;
}

int
PluginODR::Finalizer( lua_State *L )
{
	Self *library = (Self *)CoronaLuaToUserdata( L, 1 );
	
	library->fL = L;
	delete library;

	return 0;
}

PluginODR *
PluginODR::ToLibrary( lua_State *L )
{
	// library is pushed as part of the closure
	Self *library = (Self *)CoronaLuaToUserdata( L, lua_upvalueindex( 1 ) );
	return library;
}

// [Lua] odr.setEventListener( listener )
int
PluginODR::setEventListener( lua_State *L )
{
	int listenerIndex = 1;

	if ( CoronaLuaIsListener( L, listenerIndex, kEvent ) )
	{
		Self *library = ToLibrary( L );
		library->fL = L;
		CoronaLuaRef listener = CoronaLuaNewRef( L, listenerIndex );
		if ( listener )
		{
			if(library->GetListener())
			{
				CoronaLuaDeleteRef( L, library->GetListener());
			}
			library->fListener = listener;
			
			if (!library->fRequests)
			{
				library->fRequests = [[NSMutableDictionary alloc] init];
			}
			
			if (!library->fLowDiskSpaceWatcher)
			{
				library->fLowDiskSpaceWatcher = [[LowDiskSpaceWatcher alloc] initWithLibrary:library];
				[[NSNotificationCenter defaultCenter] addObserver:library->fLowDiskSpaceWatcher
														 selector:@selector(lowDiskSpaceWithNote:)
															 name:NSBundleResourceRequestLowDiskSpaceNotification
														   object:nil];
			}
		}

	}

	return 0;
}


int
PluginODR::request( lua_State *L )
{
	int index = 1;
	int results = 0;
	NSString *tag = nil;
	if ( lua_type( L, index ) == LUA_TSTRING )
	{
		tag = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}
	index ++;
	
	BOOL download = YES;
	if ( lua_type( L, index ) == LUA_TBOOLEAN )
	{
		download = lua_toboolean( L, index );
		index++;
	}
	
	CoronaLuaRef instanceListener = 0;
	if ( [tag length] && CoronaLuaIsListener( L, index, kEvent ))
	{
		instanceListener = CoronaLuaNewRef( L, index);
		index++;
	}
	
	Self *library = ToLibrary( L );
	if ( !library->fListener && !instanceListener )
	{
		CoronaLuaWarning( L, "ERROR: odr.request() - no listener set in odr.init or as last parameter to this call." );
	}
	else if ([tag length])
	{
		if (!library->fRequests)
		{
			library->fRequests = [[NSMutableDictionary alloc] init];
			library->fL = L;
		}

		BundleRequestWrapper* requestWrapper = [library->fRequests valueForKey:tag];
		if (!requestWrapper)
		{
			requestWrapper = [[BundleRequestWrapper alloc] init];
			[library->fRequests setObject:requestWrapper forKey:tag];
			[requestWrapper release]; // dictionary is holding to a reference
		}
		NSLog(@"[ODR] request tag=%@ download=%d", tag, download);
		[requestWrapper performRequestWithTag:tag
									 download:download
						  andInstanceCallback:instanceListener
								  withLibrary:library];
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: odr.request() - should receive tag name as first parameter" );
	}
	
	return results;
}

int
PluginODR::progress( lua_State *L )
{
	int results = 0;
	NSString *tag = nil;
	if ( lua_type( L, 1 ) == LUA_TSTRING )
	{
		tag = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}
	
	if ([tag length])
	{
		Self *library = ToLibrary( L );
		
		NSBundleResourceRequest* request = [[library->fRequests valueForKey:tag] request];
		if (request)
		{
			lua_pushnumber( L, request.progress.fractionCompleted );
			lua_pushnumber( L, request.progress.totalUnitCount );
			lua_pushnumber( L, request.progress.completedUnitCount );
			results = 3;
		}
		else
		{
			CoronaLuaWarning( L, "ERROR: odr.progress() - called before requesting a resource" );
			lua_pushnil( L );
			results = 1;
		}
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: odr.progress() - should receive tag name as first parameter" );
	}
	
	return results;
}

int
PluginODR::pause( lua_State *L )
{
	int results = 0;
	NSString *tag = nil;
	if ( lua_type( L, 1 ) == LUA_TSTRING )
	{
		tag = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}
	
	if ([tag length])
	{
		Self *library = ToLibrary( L );
		
		NSBundleResourceRequest* request = [[library->fRequests valueForKey:tag] request];
		if (request)
		{
			[request.progress pause];
		}
		else
		{
			CoronaLuaWarning( L, "ERROR: odr.pause() - called before requesting a resource" );
		}
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: odr.pause() - should receive tag name as first parameter" );
	}
	
	return results;
}


int
PluginODR::release( lua_State *L )
{
	int results = 0;
	NSString *tag = nil;
	if ( lua_type( L, 1 ) == LUA_TSTRING )
	{
		tag = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}
	
	if ([tag length])
	{
		Self *library = ToLibrary( L );
		
		BundleRequestWrapper *wrapper = [library->fRequests valueForKey:tag];
		NSBundleResourceRequest *request = [wrapper request];
		if (request)
		{
			NSLog(@"[ODR] release tag=%@", tag);
			[request endAccessingResources];
			wrapper.requestSucceeded = NO;
			wrapper.request = nil;
		}
		else
		{
			CoronaLuaWarning( L, "ERROR: odr.release() - called before requesting a resource" );
		}
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: odr.release() - should receive tag name as first parameter" );
	}
	
	return results;
}


int
PluginODR::resume( lua_State *L )
{
	int results = 0;
	NSString *tag = nil;
	if ( lua_type( L, 1 ) == LUA_TSTRING )
	{
		tag = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}
	
	if ([tag length])
	{
		Self *library = ToLibrary( L );
		
		NSBundleResourceRequest* request = [[library->fRequests valueForKey:tag] request];
		if (request)
		{
			[request.progress resume];
		}
		else
		{
			CoronaLuaWarning( L, "ERROR: odr.resume() - called before requesting a resource" );
		}
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: odr.resume() - should receive tag name as first parameter" );
	}
	
	return results;
}

int
PluginODR::cancel( lua_State *L )
{
	int results = 0;
	NSString *tag = nil;
	if ( lua_type( L, 1 ) == LUA_TSTRING )
	{
		tag = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}
	
	if ([tag length])
	{
		Self *library = ToLibrary( L );
		
		NSBundleResourceRequest* request = [[library->fRequests valueForKey:tag] request];
		if (request)
		{
			[request.progress cancel];
			[library->fRequests removeObjectForKey:tag];
		}
		else
		{
			CoronaLuaWarning( L, "ERROR: odr.cancel() - called before requesting a resource" );
		}
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: odr.cancel() - should receive tag name as first parameter" );
	}
	
	return results;
}

int
PluginODR::getDownloadPriority( lua_State *L )
{
	int results = 0;
	NSString *tag = nil;
	if ( lua_type( L, 1 ) == LUA_TSTRING )
	{
		tag = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}
	
	if ([tag length])
	{
		Self *library = ToLibrary( L );
		
		NSBundleResourceRequest* request = [[library->fRequests valueForKey:tag] request];
		if (request)
		{
			lua_pushnumber( L, request.loadingPriority );
			results = 1;
		}
		else
		{
			CoronaLuaWarning( L, "ERROR: odr.getDownloadPriority() - called before requesting a resource" );
		}
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: odr.getDownloadPriority() - should receive tag name as first parameter" );
	}
	
	return results;
}

int
PluginODR::setDownloadPriority( lua_State *L )
{
	int results = 0;
	NSString *tag = nil;
	if ( lua_type( L, 1 ) == LUA_TSTRING )
	{
		tag = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}
	
	double priority = 0;
	if ( lua_type( L, 2 ) == LUA_TNUMBER )
	{
		priority = lua_tonumber( L, 2 );
	}
	else if (lua_type( L, 2 ) == LUA_TSTRING && strcmp("urgent", lua_tostring(L, 2))==0 )
	{
		priority = NSBundleResourceRequestLoadingPriorityUrgent;
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: odr.setDownloadPriority() - second parameter must be a number between 0 and 1 or 'urgent'" );
	}
	
	if ([tag length])
	{
		Self *library = ToLibrary( L );
		
		NSBundleResourceRequest* request = [[library->fRequests valueForKey:tag] request];
		if (request)
		{
			request.loadingPriority = priority;
		}
		else
		{
			CoronaLuaWarning( L, "ERROR: odr.setDownloadPriority() - called before requesting a resource" );
		}
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: odr.setDownloadPriority() - should receive tag name as first parameter" );
	}
	
	return results;
}

int
PluginODR::getPreservationPriority( lua_State *L )
{
	int results = 0;
	NSString *tag = nil;
	if ( lua_type( L, 1 ) == LUA_TSTRING )
	{
		tag = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}
	
	if ([tag length])
	{
		@try
		{
			lua_pushnumber(L, [[NSBundle mainBundle] preservationPriorityForTag:tag]);
			results = 1;
		}
		@catch (NSException *exception)
		{
			CoronaLuaWarning( L, "ERROR: getPreservationPriority() - error occured while getting preservation priority of the tag '%s'", [tag UTF8String] );
		}
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: getPreservationPriority() - should receive tag name as first parameter" );
	}
	
	return results;
}

int
PluginODR::setPreservationPriority( lua_State *L )
{
	int results = 0;
	NSString *tag = nil;
	if ( lua_type( L, 1 ) == LUA_TSTRING )
	{
		tag = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}
	
	double priority = 0;
	if ( lua_type( L, 2 ) == LUA_TNUMBER )
	{
		priority = lua_tonumber( L, 2 );
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: odr.setPreservationPriority() - second parameter must be a number between 0 and 1" );
	}
	
	if ([tag length])
	{
		@try
		{
			[[NSBundle mainBundle] setPreservationPriority:priority forTags:[NSSet setWithObject:tag]];
		}
		@catch (NSException *exception)
		{
			CoronaLuaWarning( L, "ERROR: setPreservationPriority() - error occured while setting priority to the tag '%s'", [tag UTF8String] );
		}
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: setPreservationPriority() - should receive tag name as first parameter" );
	}
	
	return results;
}

int
PluginODR::path( lua_State *L )
{
	int results = 0;
	NSString *resource = nil;
	if ( lua_type( L, 1 ) == LUA_TSTRING )
	{
		resource = [NSString stringWithUTF8String:lua_tostring( L,  1 )];
	}

	if ([resource length])
	{
		@try
		{
			NSString *path = [[NSBundle mainBundle] pathForResource:resource ofType:nil];
			if (path)
			{
				lua_pushstring( L, [path UTF8String]);
			}
			else
			{
				lua_pushnil( L );
			}
			results = 1;
		}
		@catch (NSException *exception)
		{
			CoronaLuaWarning( L, "ERROR: path() - error occured when fetching path for resource '%s'", [resource UTF8String] );
		}
	}
	else
	{
		CoronaLuaWarning( L, "ERROR: path() - should receive resource name as only parameter" );
	}
	
	return results;
}

// [Lua] odr.verify( tag, markerPath, listPath [, { hash = bool, limit = n }], listener )
// markerPath: the pack's marker, relative to the app's root, as the pack's list names its files.
// listPath: the absolute path of the build's list of the pack. Call it while the tag is accessed.
int
PluginODR::verify( lua_State *L )
{
	NSString *tag = lua_type( L, 1 ) == LUA_TSTRING ? [NSString stringWithUTF8String:lua_tostring( L, 1 )] : nil;
	NSString *marker = lua_type( L, 2 ) == LUA_TSTRING ? [NSString stringWithUTF8String:lua_tostring( L, 2 )] : nil;
	NSString *listPath = lua_type( L, 3 ) == LUA_TSTRING ? [NSString stringWithUTF8String:lua_tostring( L, 3 )] : nil;
	int index = 4;
	BOOL hash = NO;
	NSUInteger limit = 20;
	if ( lua_type( L, index ) == LUA_TTABLE )
	{
		lua_getfield( L, index, "hash" );
		hash = lua_toboolean( L, -1 );
		lua_pop( L, 1 );
		lua_getfield( L, index, "limit" );
		if ( lua_type( L, -1 ) == LUA_TNUMBER && lua_tonumber( L, -1 ) >= 0 ) { limit = (NSUInteger)lua_tonumber( L, -1 ); }
		lua_pop( L, 1 );
		index++;
	}
	if ( ! [tag length] || ! [marker length] || ! [listPath length] || ! CoronaLuaIsListener( L, index, kEvent ) )
	{
		CoronaLuaWarning( L, "ERROR: odr.verify() - expects tag, markerPath, listPath, [options], listener" );
		return 0;
	}

	CoronaLuaRef listener = CoronaLuaNewRef( L, index );
	Self *library = ToLibrary( L );
	library->fL = L;
	NSLog( @"[ODR] verify tag=%@ marker=%@ hash=%d", tag, marker, hash );
	dispatch_async( dispatch_get_global_queue( QOS_CLASS_UTILITY, 0 ), ^{
		NSDictionary *result;
		@autoreleasepool {
			result = [VerifyPack( marker, listPath, hash, limit ) retain];
		}
		dispatch_async( dispatch_get_main_queue(), ^{
			NSLog( @"[ODR] verify done tag=%@ outcome=%@ checked=%@ missing=%@ ms=%@", tag, result[@"outcome"],
				result[@"checked"], result[@"missingCount"], result[@"ms"] );
			library->DispatchVerify( tag, result, listener );
			[result release];
		} );
	} );
	return 0;
}

static void PushStringArray( lua_State *L, NSArray *strings )
{
	lua_createtable( L, (int)strings.count, 0 );
	int i = 0;
	for ( NSString *string in strings )
	{
		lua_pushstring( L, string.UTF8String );
		lua_rawseti( L, -2, ++i );
	}
}

void
PluginODR::DispatchVerify(NSString *tag, NSDictionary *result, CoronaLuaRef listener)
{
	if ( ! fL || ! listener ) { return; }
	lua_State *L = fL;

	CoronaLuaNewEvent( L, kEvent );
	lua_pushstring( L, "verify" );
	lua_setfield( L, -2, CoronaEventTypeKey() );
	lua_pushstring( L, tag.UTF8String );
	lua_setfield( L, -2, "tag" );
	lua_pushboolean( L, ! [result[@"outcome"] isEqualToString:@"ok"] );
	lua_setfield( L, -2, CoronaEventIsErrorKey() );

	for ( NSString *key in result )
	{
		id value = result[key];
		if ( [value isKindOfClass:[NSString class]] ) { lua_pushstring( L, [value UTF8String] ); }
		else if ( [value isKindOfClass:[NSArray class]] ) { PushStringArray( L, value ); }
		else if ( [value isKindOfClass:[NSNumber class]] && strcmp( [value objCType], @encode( BOOL ) ) == 0 ) { lua_pushboolean( L, [value boolValue] ); }
		else if ( [value isKindOfClass:[NSNumber class]] ) { lua_pushnumber( L, [value doubleValue] ); }
		else { continue; }
		lua_setfield( L, -2, key.UTF8String );
	}

	CoronaLuaDispatchEvent( L, listener, 0 );
	CoronaLuaDeleteRef( L, listener );
}

void
PluginODR::DispatchLowDiskWarning()
{
	if (!fL || !GetListener())
	{
		return;
	}
	lua_State *L = fL;
	
	CoronaLuaNewEvent( L, kEvent );
	
	lua_pushstring(L, "lowDiskSpace");
	lua_setfield( L, -2, CoronaEventTypeKey());
	
	lua_pushboolean( L, true );
	lua_setfield( L, -2, CoronaEventIsErrorKey());
	
	CoronaLuaDispatchEvent( L, GetListener(), 0 );
}

void
PluginODR::PushResourceAvailableEvent(lua_State *L, NSString *tag, bool available, NSError* error)
{
	CoronaLuaNewEvent( L, kEvent );
	
	lua_pushstring(L, "complete");
	lua_setfield( L, -2, CoronaEventTypeKey());
	
	lua_pushboolean( L, !available );
	lua_setfield( L, -2, CoronaEventIsErrorKey());
	
	if(tag)
	{
		lua_pushstring( L, [tag UTF8String]);
		lua_setfield( L, -2, "tag" );
	}
	
	if (error)
	{
		lua_pushnumber( L, error.code);
		lua_setfield( L, -2, "errorCode" );
		
		lua_pushstring( L, [error.localizedDescription UTF8String]);
		lua_setfield( L, -2, "error" );
	}
	
}

void
PluginODR::DispatchResourceAvailable(NSString *tag, bool available, NSError* error, CoronaLuaRef instanceCallback)
{
	if (!fL)
	{
		return;
	}
	lua_State *L = fL;
	
	if (instanceCallback)
	{
		PushResourceAvailableEvent(L, tag, available, error);
		CoronaLuaDispatchEvent( L, instanceCallback, 0 );
	}
	
	if (GetListener())
	{
		PushResourceAvailableEvent(L, tag, available, error);
		CoronaLuaDispatchEvent( L, GetListener(), 0 );
	}
}

// ----------------------------------------------------------------------------

CORONA_EXPORT int luaopen_plugin_onDemandResources( lua_State *L )
{
	return PluginODR::Open( L );
}
