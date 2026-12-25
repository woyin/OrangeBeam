import Foundation
import OrangeBeamCore

func runATVVProtocolTests() {
    runTest("xiaomi_ble_deadlines_and_retry_budget") {
        var link = XiaomiBLELink()
        link.connect(now: 0)
        checkEqual(link.timeout(now: 9), nil)
        checkEqual(link.timeout(now: 10), .disconnect)
        checkEqual(link.retryDelay(), 2)
        link.connect(now: 12)
        link.connected(now: 13)
        checkEqual(link.timeout(now: 22), nil)
        checkEqual(link.timeout(now: 23), .disconnect)
        checkEqual(link.retryDelay(), 4)
        checkEqual(link.retryDelay(), 8)
        checkEqual(link.retryDelay(), nil)
        link = XiaomiBLELink()
        link.connected(now: 0)
        check(!link.acceptCapabilities())
        check(link.requestCapabilities())
        check(!link.requestCapabilities())
        for attempt in 1...3 {
            let now = Double(attempt - 1) * 2
            checkEqual(link.nextWrite(mode: .unacknowledged, now: now), .capabilities)
            checkEqual(link.timeout(now: now + 2), attempt == 3 ? .disconnect : .retryCapabilities)
        }
    }

    runTest("xiaomi_ble_backpressure_ack_and_failure") {
        typealias Mode = XiaomiBLELink.WriteMode
        checkEqual(Mode.select(withoutResponse: true, withResponse: false, writable: false), .blocked)
        checkEqual(Mode.select(withoutResponse: false, withResponse: false, writable: true), nil)
        checkEqual(Mode.select(withoutResponse: false, withResponse: true, writable: false), .acknowledged)
        checkEqual(Mode.select(withoutResponse: true, withResponse: true, writable: true), .unacknowledged)
        var link = XiaomiBLELink()
        link.connected(now: 0)
        check(link.requestCapabilities())
        checkEqual(link.nextWrite(mode: .blocked, now: 0), nil)
        check(!link.acceptCapabilities())
        checkEqual(link.nextWrite(mode: .acknowledged, now: 1), .capabilities)
        check(link.acceptCapabilities())
        check(!link.acceptCapabilities())
        check(link.open())
        checkEqual(link.nextWrite(mode: .unacknowledged, now: 1), nil)
        check(link.acknowledge(success: true))
        checkEqual(link.nextWrite(mode: .acknowledged, now: 2), .open)
        check(!link.acknowledge(success: false))
        checkEqual(link.sessionID, nil)
        check(!link.start(2))
        link.connected(now: 3)
        check(link.requestCapabilities())
        checkEqual(link.nextWrite(mode: .blocked, now: 3), nil)
        checkEqual(link.timeout(now: 6), .disconnect)
    }

    runTest("xiaomi_ble_stream_late_notifications_and_reconnect") {
        var link = XiaomiBLELink()
        link.connected(now: 0)
        check(link.requestCapabilities())
        checkEqual(link.nextWrite(mode: .unacknowledged, now: 0), .capabilities)
        check(link.acceptCapabilities())
        checkEqual(link.timeout(now: 99), nil)
        check(!link.start(7))
        check(link.remoteStart(115))
        checkEqual(link.sessionID, 115)
        check(!link.open()) // Already opened by remote START; do not send duplicate MIC_OPEN.
        checkEqual(link.remoteStop(), 115)
        check(link.open())
        check(!link.start(7))
        check(link.close())
        checkEqual(link.nextWrite(mode: .unacknowledged, now: 1), nil)
        check(link.open())
        checkEqual(link.nextWrite(mode: .unacknowledged, now: 2), .open)
        check(link.start(7))
        check(!link.start(7))
        check(!link.start(8))
        checkEqual(link.remoteStop(), 7)
        checkEqual(link.remoteStop(), nil)
        check(!link.start(7))
        check(link.open())
        checkEqual(link.nextWrite(mode: .unacknowledged, now: 3), .open)
        check(link.start(9))
        check(link.close())
        checkEqual(link.nextWrite(mode: .unacknowledged, now: 4), .close(9))
        checkEqual(link.remoteStop(), nil)
        link.connect(now: 5)
        check(!link.start(9))
        check(!link.acceptCapabilities())
    }

    runTest("xiaomi_ble_audio_first_and_ack_timeout") {
        var link = XiaomiBLELink()
        link.connected(now: 0)
        check(link.requestCapabilities())
        checkEqual(link.nextWrite(mode: .unacknowledged, now: 0), .capabilities)
        check(link.acceptCapabilities())
        check(link.open())
        checkEqual(link.nextWrite(mode: .acknowledged, now: 1), .open)
        check(link.start(nil)) // audio before START, no device ID yet
        check(!link.start(42))
        checkEqual(link.sessionID, 0)
        check(link.close())
        check(link.acknowledge(success: true))
        checkEqual(link.nextWrite(mode: .acknowledged, now: 2), .close(42))
        check(link.open())
        checkEqual(link.timeout(now: 5), .disconnect)
        link.reset()
        checkEqual(link.deadline, nil)
        checkEqual(link.nextWrite(mode: .unacknowledged, now: 6), nil)
        check(!link.opened)
    }

    runTest("atvv_uuids_and_commands") {
        checkEqual(ATVVProtocol.serviceUUID, "AB5E0001-5A21-4F05-BC7D-AF01F617B664")
        checkEqual(ATVVProtocol.transmitUUID, "AB5E0002-5A21-4F05-BC7D-AF01F617B664")
        checkEqual(ATVVProtocol.audioUUID, "AB5E0003-5A21-4F05-BC7D-AF01F617B664")
        checkEqual(ATVVProtocol.controlUUID, "AB5E0004-5A21-4F05-BC7D-AF01F617B664")
        checkEqual(ATVVProtocol.getCapabilitiesV10, Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03]))

        checkEqual(ATVVProtocol.microphoneOpen(version: 0x0100, codec: 0x02), Data([0x0C, 0x00]))
        checkEqual(ATVVProtocol.microphoneOpen(version: 0x0090, codec: 0x02), Data([0x0C, 0x00, 0x02]))
        checkEqual(ATVVProtocol.microphoneClose(version: 0x0100, sessionID: 0x05), Data([0x0D, 0x05]))
        checkEqual(ATVVProtocol.microphoneClose(version: 0x0090, sessionID: 0x05), Data([0x0D]))
        checkEqual(ATVVProtocol.microphoneExtend(version: 0x0100, sessionID: 0x05), Data([0x0E, 0x05]))
        checkEqual(ATVVProtocol.microphoneExtend(version: 0x0090, sessionID: 0x05), nil)
    }

    runTest("atvv_audio_support_and_stop_reason") {
        check(ATVVProtocol.supportsAudio(sampleRate: 16000))
        check(!ATVVProtocol.supportsAudio(sampleRate: 8000))
        check(!ATVVProtocol.supportsAudio(sampleRate: 48000))

        checkEqual(ATVVProtocol.voiceStopReason(for: [0x00, 0x08]), .remoteTimeout)
        checkEqual(ATVVProtocol.voiceStopReason(for: [0x00, 0x00]), .remoteRelease)
        checkEqual(ATVVProtocol.voiceStopReason(for: [0x08]), .remoteRelease)
        checkEqual(ATVVProtocol.voiceStopReason(for: []), .remoteRelease)
    }

    runTest("atvv_capabilities_parse") {
        // v1.0 normal layout
        let v10 = ATVVCapabilities.parse(Data([0x0B, 0x01, 0x00, 0x03, 0x01, 0x00, 0x78]))
        checkEqual(v10?.version, 0x0100)
        checkEqual(v10?.codecs, 0x03)
        checkEqual(v10?.interaction, 0x01)
        checkEqual(v10?.frameSize, 120)
        checkEqual(v10?.selectedCodec, 0x02)
        checkEqual(v10?.sampleRate, 16000)

        // v0.9 layout
        let v09 = ATVVCapabilities.parse(Data([0x0B, 0x00, 0x09, 0x00, 0x02, 0x00, 0xF0, 0x00, 0x00]))
        checkEqual(v09?.version, 0x0009)
        checkEqual(v09?.codecs, 0x02)
        checkEqual(v09?.interaction, 0)
        checkEqual(v09?.frameSize, 240)
        checkEqual(v09?.selectedCodec, 0x02)
        checkEqual(v09?.sampleRate, 16000)

        // frame size 0 falls back to 120
        let zeroFrame = ATVVCapabilities.parse(Data([0x0B, 0x01, 0x00, 0x01, 0x01, 0x00, 0x00]))
        checkEqual(zeroFrame?.frameSize, 120)
        checkEqual(zeroFrame?.selectedCodec, 0x01)
        checkEqual(zeroFrame?.sampleRate, 8000)

        // codecs == 0 fallback
        let fallback = ATVVCapabilities.parse(Data([0x0B, 0x01, 0x00, 0x00, 0x03, 0x00, 0x78, 0x00, 0x00]))
        checkEqual(fallback?.codecs, 0x03)
        checkEqual(fallback?.interaction, 0x03)
        checkEqual(fallback?.selectedCodec, 0x02)
        checkEqual(fallback?.sampleRate, 16000)

        // codecs == 0 with no interaction bits does not fallback
        let noFallback = ATVVCapabilities.parse(Data([0x0B, 0x01, 0x00, 0x00, 0x00, 0x00, 0x78, 0x00, 0x00]))
        checkEqual(noFallback?.codecs, 0)
        checkEqual(noFallback?.selectedCodec, 0x01)
        checkEqual(noFallback?.sampleRate, 8000)

        // invalid payloads
        checkEqual(ATVVCapabilities.parse(Data()), nil)
        checkEqual(ATVVCapabilities.parse(Data([0x0A, 0x01, 0x00, 0x03, 0x01, 0x00, 0x78])), nil)
        checkEqual(ATVVCapabilities.parse(Data([0x0B, 0x01, 0x00, 0x03])), nil)
        checkEqual(ATVVCapabilities.parse(Data([0x0B, 0x00, 0x09, 0x00, 0x02, 0x00, 0x78])), nil)
    }

    runTest("atvv_adpcm_decode_vectors") {
        let decoder = IMAADPCMDecoder()
        checkEqual(decoder.predictor, 0)
        checkEqual(decoder.stepIndex, 0)
        checkEqual(decoder.lowNibbleFirst, false)

        // all zero bytes stay at zero
        checkEqual(decoder.decode(Data([0x00, 0x00, 0x00])), [0, 0, 0, 0, 0, 0])
        checkEqual(decoder.predictor, 0)
        checkEqual(decoder.stepIndex, 0)

        // known nibble sequence: high nibble 0, low nibble 7
        decoder.reset()
        let decoded = decoder.decode(Data([0x07]))
        checkEqual(decoded, [0, 11])
        checkEqual(decoder.predictor, 11)
        checkEqual(decoder.stepIndex, 8)

        // step index / predictor clamp boundaries
        decoder.reset(predictor: 0, stepIndex: 88)
        checkEqual(decoder.decode(Data([0x78])), [32767, 28672])
        checkEqual(decoder.predictor, 28672)
        checkEqual(decoder.stepIndex, 87)

        decoder.reset(predictor: 40000, stepIndex: 200)
        checkEqual(decoder.predictor, 32767)
        checkEqual(decoder.stepIndex, 88)

        decoder.reset(predictor: -32768, stepIndex: 0)
        checkEqual(decoder.decode(Data([0x88])), [-32768, -32768])
    }

    runTest("atvv_adpcm_low_nibble_first") {
        let decoder = IMAADPCMDecoder()
        decoder.lowNibbleFirst = true
        let decoded = decoder.decode(Data([0x07]))
        checkEqual(decoded, [11, 13])
        checkEqual(decoder.predictor, 13)
        checkEqual(decoder.stepIndex, 7)
    }

    runTest("atvv_pcm_postprocessor") {
        checkEqual(PCMPostprocessor.process([], gainDB: 0), [])
        checkEqual(PCMPostprocessor.process([0, 100, 0], gainDB: 0), [0, 50, 0])
        checkEqual(PCMPostprocessor.process([100, 100], gainDB: 0), [100, 100])

        // gain clamp at +24 dB
        checkEqual(PCMPostprocessor.process([1000], gainDB: 100), [15849])
        // gain clamp at -24 dB
        checkEqual(PCMPostprocessor.process([1000], gainDB: -100), [63])
        // non-finite gain treated as 0 dB
        checkEqual(PCMPostprocessor.process([1000], gainDB: .nan), [1000])
        checkEqual(PCMPostprocessor.process([1000], gainDB: .infinity), [1000])
        // Int16 clamp
        checkEqual(PCMPostprocessor.process([32767], gainDB: 24), [32767])
        checkEqual(PCMPostprocessor.process([-32768], gainDB: 24), [-32768])
    }

    runTest("atvv_frame_accumulator") {
        var accumulator = FrameAccumulator()
        checkEqual(accumulator.pending, Data())
        checkEqual(accumulator.append(Data([1, 2, 3]), frameSize: 0), [])
        checkEqual(accumulator.pending, Data())

        var frames = accumulator.append(Data([1, 2, 3]), frameSize: 2)
        checkEqual(frames, [Data([1, 2])])
        checkEqual(accumulator.pending, Data([3]))

        frames = accumulator.append(Data([4, 5, 6]), frameSize: 2)
        checkEqual(frames, [Data([3, 4]), Data([5, 6])])
        checkEqual(accumulator.pending, Data())

        frames = accumulator.append(Data([7, 8, 9]), frameSize: 2)
        checkEqual(frames, [Data([7, 8])])
        checkEqual(accumulator.pending, Data([9]))

        accumulator.reset()
        checkEqual(accumulator.pending, Data())
    }
}
