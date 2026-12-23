//
//  LocationService.m
//  iOS6AIChat
//

#import "LocationService.h"
#import "MbedTLSHTTPClient.h"
#import <CoreLocation/CoreLocation.h>
#import <dispatch/dispatch.h>
#include <math.h>

static LocationService *gSharedLocationService = nil;

@interface LocationService () <CLLocationManagerDelegate>
@property (nonatomic, retain) CLLocationManager *locationManager;
@property (nonatomic, retain) CLLocation *bestLocation;
@property (nonatomic, copy) void (^completionBlock)(NSDictionary *info, NSError *error);
@property (nonatomic, assign) BOOL activeRequest;
@property (nonatomic, assign) BOOL reverseGeocodingStarted;
@end

@implementation LocationService

@synthesize locationManager = _locationManager;
@synthesize bestLocation = _bestLocation;
@synthesize completionBlock = _completionBlock;
@synthesize activeRequest = _activeRequest;
@synthesize reverseGeocodingStarted = _reverseGeocodingStarted;

+ (LocationService *)sharedInstance
{
    @synchronized(self) {
        if (!gSharedLocationService) {
            gSharedLocationService = [[LocationService alloc] init];
        }
    }
    return gSharedLocationService;
}

- (void)fetchCurrentLocationWithCompletion:(void (^)(NSDictionary *info, NSError *error))completion
{
    void (^blockCopy)(NSDictionary *, NSError *) = [completion copy];
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _startLocationRequest:blockCopy];
            [blockCopy release];
        });
    } else {
        [self _startLocationRequest:blockCopy];
        [blockCopy release];
    }
}

- (void)_startLocationRequest:(void (^)(NSDictionary *, NSError *))block
{
    // If a previous request is still in flight, finish it with a friendly notice
    // so its completion isn't left dangling forever.
    if (_activeRequest && _completionBlock) {
        void (^oldBlock)(NSDictionary *, NSError *) = [_completionBlock retain];
        [_completionBlock release];
        _completionBlock = nil;
        _activeRequest = NO;
        oldBlock(nil, [NSError errorWithDomain:@"LocationService" code:-9
                                      userInfo:@{NSLocalizedDescriptionKey: @"位置请求被新的请求替代"}]);
        [oldBlock release];
    }

    self.completionBlock = block;
    self.bestLocation = nil;
    self.activeRequest = YES;
    self.reverseGeocodingStarted = NO;

    if (![CLLocationManager locationServicesEnabled]) {
        [self _startIPFallback];
        return;
    }

    if (!_locationManager) {
        CLLocationManager *mgr = [[CLLocationManager alloc] init];
        mgr.delegate = self;
        self.locationManager = mgr;
        [mgr release];
    }

    int status = (int)[CLLocationManager authorizationStatus];
    if (status == kCLAuthorizationStatusDenied || status == kCLAuthorizationStatusRestricted) {
        [self _startIPFallback];
        return;
    }

    if (status == kCLAuthorizationStatusNotDetermined) {
        SEL reqSel = NSSelectorFromString(@"requestWhenInUseAuthorization");
        if ([_locationManager respondsToSelector:reqSel]) {
            [_locationManager performSelector:reqSel];
        }
    }

    _locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters;
    [_locationManager startUpdatingLocation];

    // Immediate cached fix if fresh (< 45s)
    CLLocation *cached = [_locationManager location];
    if (cached && fabs([cached.timestamp timeIntervalSinceNow]) < 45.0) {
        [self _handleLocation:cached];
    }

    // 12s overall GPS deadline -> fallback to IP if no fix yet
    __block LocationService *selfRef = self;
    [selfRef retain];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (selfRef.activeRequest) {
            if (selfRef.bestLocation) {
                [selfRef.locationManager stopUpdatingLocation];
                [selfRef _finishWithLocation:selfRef.bestLocation placemark:nil source:@"gps"];
            } else {
                [selfRef _startIPFallback];
            }
        }
        [selfRef release];
    });
}

- (void)_handleLocation:(CLLocation *)loc
{
    if (!_activeRequest || !loc) return;
    if (_bestLocation && [loc.timestamp timeIntervalSinceDate:_bestLocation.timestamp] < 0) return;

    self.bestLocation = loc;
    // Accuracy good enough (< 150m) -> finish; otherwise accept best fix after timeout
    if (loc.horizontalAccuracy >= 0 && loc.horizontalAccuracy <= 150.0) {
        [_locationManager stopUpdatingLocation];
        [self _reverseGeocodeAndFinish:loc];
    }
}

- (void)_reverseGeocodeAndFinish:(CLLocation *)loc
{
    if (!_activeRequest || !loc) return;
    if (_reverseGeocodingStarted) return;
    self.reverseGeocodingStarted = YES;

    // Safety timer: if geocoder hangs, finish with coordinates after 6s
    __block LocationService *selfRef = self;
    [selfRef retain];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (selfRef.activeRequest && selfRef.bestLocation) {
            [selfRef _finishWithLocation:selfRef.bestLocation placemark:nil source:@"gps"];
        }
        [selfRef release];
    });

    CLGeocoder *geocoder = [[CLGeocoder alloc] init];
    [geocoder reverseGeocodeLocation:loc completionHandler:^(NSArray *placemarks, NSError *error) {
        (void)error;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.activeRequest) return;
            CLPlacemark *pm = [placemarks count] > 0 ? [placemarks objectAtIndex:0] : nil;
            [self _finishWithLocation:self.bestLocation ?: loc placemark:pm source:@"gps"];
        });
    }];
    [geocoder release];
}

- (void)_startIPFallback
{
    if (!_activeRequest) return;
    [_locationManager stopUpdatingLocation];
    if (_bestLocation) {
        // Have GPS coords but reverse geocode may still help
        [self _reverseGeocodeAndFinish:_bestLocation];
        return;
    }

    __block LocationService *selfRef = self;
    [selfRef retain];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSURL *url = [NSURL URLWithString:@"http://ip-api.com/json/?fields=status,country,countryCode,regionName,city,zip,lat,lon,timezone"];
        NSDictionary *respHeaders = nil;
        NSInteger statusCode = 0;
        NSError *err = nil;
        NSData *data = [MbedTLSHTTPClient syncDataWithURL:url
                                                   method:@"GET"
                                                  headers:@{@"Accept": @"application/json"}
                                                     body:nil
                                                  timeout:12.0
                                                 maxBytes:65536
                                          responseHeaders:&respHeaders
                                               statusCode:&statusCode
                                                    error:&err];
        NSDictionary *json = nil;
        if (data && statusCode >= 200 && statusCode < 300) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) json = obj;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (selfRef.activeRequest) {
                if (json && [[json objectForKey:@"status"] isEqualToString:@"success"]) {
                    NSNumber *lat = [json objectForKey:@"lat"];
                    NSNumber *lon = [json objectForKey:@"lon"];
                    if ([lat isKindOfClass:[NSNumber class]] && [lon isKindOfClass:[NSNumber class]]) {
                        NSMutableString *addr = [NSMutableString string];
                        NSString *country = [json objectForKey:@"country"];
                        NSString *region = [json objectForKey:@"regionName"];
                        NSString *city = [json objectForKey:@"city"];
                        if ([region isKindOfClass:[NSString class]] && region.length) [addr appendString:region];
                        if ([city isKindOfClass:[NSString class]] && city.length && [addr rangeOfString:city].location == NSNotFound) {
                            if (addr.length) [addr appendString:@", "];
                            [addr appendString:city];
                        }
                        if ([country isKindOfClass:[NSString class]] && country.length) {
                            if (addr.length) [addr appendString:@", "];
                            [addr appendString:country];
                        }
                        NSMutableDictionary *info = [NSMutableDictionary dictionary];
                        [info setObject:lat forKey:@"latitude"];
                        [info setObject:lon forKey:@"longitude"];
                        [info setObject:addr forKey:@"address"];
                        if ([country isKindOfClass:[NSString class]]) [info setObject:country forKey:@"country"];
                        if ([region isKindOfClass:[NSString class]]) [info setObject:region forKey:@"region"];
                        if ([city isKindOfClass:[NSString class]]) [info setObject:city forKey:@"locality"];
                        id zipObj = [json objectForKey:@"zip"];
                        id tzObj = [json objectForKey:@"timezone"];
                        if ([zipObj isKindOfClass:[NSString class]]) [info setObject:zipObj forKey:@"postalCode"];
                        if ([tzObj isKindOfClass:[NSString class]]) [info setObject:tzObj forKey:@"timezone"];
                        [info setObject:@"ip" forKey:@"source"];
                        [selfRef _finishWithInfo:info];
                    } else {
                        [selfRef _finishWithError:err ?: [NSError errorWithDomain:@"LocationService" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"IP 定位返回无效坐标"}]];
                    }
                } else {
                    [selfRef _finishWithError:err ?: [NSError errorWithDomain:@"LocationService" code:-3 userInfo:@{NSLocalizedDescriptionKey: @"GPS 不可用且 IP 定位失败"}]];
                }
            }
            [selfRef release];
        });
    });
}

- (void)_finishWithLocation:(CLLocation *)loc placemark:(CLPlacemark *)pm source:(NSString *)source
{
    if (!loc) {
        [self _finishWithError:[NSError errorWithDomain:@"LocationService" code:-4 userInfo:@{NSLocalizedDescriptionKey: @"无位置数据"}]];
        return;
    }
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    double lat = round(loc.coordinate.latitude * 1000000.0) / 1000000.0;
    double lon = round(loc.coordinate.longitude * 1000000.0) / 1000000.0;
    [info setObject:[NSNumber numberWithDouble:lat] forKey:@"latitude"];
    [info setObject:[NSNumber numberWithDouble:lon] forKey:@"longitude"];
    if (loc.verticalAccuracy >= 0) {
        [info setObject:[NSNumber numberWithDouble:round(loc.altitude * 10.0) / 10.0] forKey:@"altitude"];
        [info setObject:[NSNumber numberWithDouble:loc.verticalAccuracy] forKey:@"verticalAccuracy"];
    }
    if (loc.horizontalAccuracy >= 0) {
        [info setObject:[NSNumber numberWithDouble:loc.horizontalAccuracy] forKey:@"horizontalAccuracy"];
    }
    if (loc.speed >= 0) {
        [info setObject:[NSNumber numberWithDouble:loc.speed] forKey:@"speed"];
    }
    if (loc.timestamp) {
        NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
        [fmt setDateFormat:@"yyyy-MM-dd HH:mm:ss Z"];
        [info setObject:[fmt stringFromDate:loc.timestamp] forKey:@"timestamp"];
        [fmt release];
    }

    if (pm) {
        NSMutableString *addr = [NSMutableString string];
        NSArray *parts = @[pm.country ?: @"", pm.administrativeArea ?: @"", pm.subAdministrativeArea ?: @"",
                           pm.locality ?: @"", pm.subLocality ?: @"", pm.thoroughfare ?: @"", pm.subThoroughfare ?: @""];
        for (NSString *p in parts) {
            if ([p isKindOfClass:[NSString class]] && p.length > 0 && [addr rangeOfString:p].location == NSNotFound) {
                [addr appendString:p];
            }
        }
        if (addr.length == 0 && pm.name) [addr appendString:pm.name];
        if (addr.length > 0) [info setObject:addr forKey:@"address"];
        if (pm.locality) [info setObject:pm.locality forKey:@"locality"];
        if (pm.administrativeArea) [info setObject:pm.administrativeArea forKey:@"region"];
        if (pm.country) [info setObject:pm.country forKey:@"country"];
        if (pm.postalCode) [info setObject:pm.postalCode forKey:@"postalCode"];
    }
    [info setObject:source forKey:@"source"];
    [self _finishWithInfo:info];
}

- (void)_finishWithInfo:(NSDictionary *)info
{
    if (!_activeRequest) return;
    self.activeRequest = NO;
    void (^block)(NSDictionary *, NSError *) = [_completionBlock retain];
    [_completionBlock release];
    _completionBlock = nil;
    if (block) {
        block(info, nil);
        [block release];
    }
}

- (void)_finishWithError:(NSError *)error
{
    if (!_activeRequest) return;
    self.activeRequest = NO;
    void (^block)(NSDictionary *, NSError *) = [_completionBlock retain];
    [_completionBlock release];
    _completionBlock = nil;
    if (block) {
        block(nil, error);
        [block release];
    }
}

#pragma mark - CLLocationManagerDelegate

- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray *)locations
{
    if ([locations count] > 0) {
        [self _handleLocation:[locations lastObject]];
    }
}

- (void)locationManager:(CLLocationManager *)manager didUpdateToLocation:(CLLocation *)newLocation fromLocation:(CLLocation *)oldLocation
{
    (void)manager; (void)oldLocation;
    [self _handleLocation:newLocation];
}

- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error
{
    (void)manager;
    if (!_activeRequest) return;
    if (_bestLocation) {
        [_locationManager stopUpdatingLocation];
        [self _finishWithLocation:_bestLocation placemark:nil source:@"gps"];
    } else if ([error code] != kCLErrorLocationUnknown) {
        [self _startIPFallback];
    }
}

- (void)locationManager:(CLLocationManager *)manager didChangeAuthorizationStatus:(CLAuthorizationStatus)status
{
    (void)manager;
    if (!_activeRequest) return;
    if (status == kCLAuthorizationStatusAuthorized || status == (CLAuthorizationStatus)3 || status == (CLAuthorizationStatus)4) {
        [_locationManager startUpdatingLocation];
    } else if (status == kCLAuthorizationStatusDenied || status == kCLAuthorizationStatusRestricted) {
        [self _startIPFallback];
    }
}

- (void)dealloc
{
    [_locationManager stopUpdatingLocation];
    _locationManager.delegate = nil;
    [_locationManager release];
    [_bestLocation release];
    [_completionBlock release];
    [super dealloc];
}

@end
