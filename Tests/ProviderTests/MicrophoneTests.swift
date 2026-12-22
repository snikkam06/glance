import AVFoundation
import XCTest
@testable import Providers

final class MicrophoneTests: XCTestCase {
    func testBuiltInArrayConvertsEachChannelToMono() throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
        let source = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channelLayout: layout))
        let destination = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000,
                                                      channels: 1, interleaved: true))
        for active in 0..<3 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 2400))
            buffer.frameLength = 2400
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for channel in 0..<3 {
                for i in 0..<2400 {
                    channels[channel][i] = channel == active ? 0.1 * sin(Float(i) / 10) : 0
                }
            }
            let pcm = try XCTUnwrap(Converter(to: destination).convert(buffer))
            XCTAssertTrue(pcm.contains { $0 != 0 }, "Lost input channel \(active)")
        }
    }
}
