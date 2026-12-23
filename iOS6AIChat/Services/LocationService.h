//
//  LocationService.h
//  iOS6AIChat
//
//  Fetches current GPS coordinates, altitude, accuracy and reverse-geocoded
//  address via CoreLocation, falling back to IP geolocation if GPS is
//  unavailable / denied. Completion is always called once on the main thread.
//

#import <Foundation/Foundation.h>

@interface LocationService : NSObject

+ (LocationService *)sharedInstance;

// info keys (all optional except latitude/longitude when success):
//   latitude (NSNumber), longitude (NSNumber), altitude (NSNumber, meters),
//   horizontalAccuracy (NSNumber, m), verticalAccuracy (NSNumber, m),
//   speed (NSNumber, m/s), timestamp (NSString), address (NSString),
//   locality/region/country/postalCode (NSString), source (@"gps" or @"ip")
- (void)fetchCurrentLocationWithCompletion:(void (^)(NSDictionary *info, NSError *error))completion;

@end
