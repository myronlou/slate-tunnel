#import "PacketInputBridge.h"

void SlateSendMutablePackets(CoreEngine *engine, NSMutableData *batch) {
    // SendPackets copies valid packet bytes into the stack before returning.
    [engine sendPackets:batch];
}
