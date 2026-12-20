Source: https://github.com/tumtumtum/StreamingKit
Pinned revision: 8e592b67412bb151fb646c064c4b6fd3f216433f

The original source headers retain the upstream redistribution terms. The full
license is included in the app as Resources/StreamingKit-LICENSE.txt and the
required acknowledgement is displayed in the settings screen.

Local changes: STKAudioPlayer exposes the existing PCM buffer frame count as a
read-only bufferedSeconds property. EOF delegate progress now uses the same
seek-seconds plus canonical frames clock as the public progress getter, fixing
the upstream progressInFrames one-second/seek conversion error. CloudMusic implements its growing-file
STKDataSource and player delegate adapter in Sources/StreamingPlayback.{h,m}.
The IPv6 include uses the public netinet/in.h header for current SDKs. The
upstream network and codec implementations otherwise remain unchanged.
