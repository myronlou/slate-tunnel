#import <Foundation/Foundation.h>
#import <SlateCore/SlateCore.h>

NS_ASSUME_NONNULL_BEGIN

// The pinned Go Mobile binding can borrow mutable byte arrays during a
// synchronous call. Keep NSMutableData's identity across the Swift boundary.
void SlateSendMutablePackets(CoreEngine *engine, NSMutableData *batch);

NS_ASSUME_NONNULL_END
