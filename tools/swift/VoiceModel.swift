// Narrator voice model test (Mac). Trains an MLSoundClassifier (narrator vs other)
// on clips from some episodes, then scores every window of a test episode's MP3.
//
// build: swiftc -O tools/swift/VoiceModel.swift -o work/bin/voicemodel
// usage: work/bin/voicemodel CLIPDIR OUTJSON[,OUTJSON...] TEST_AUDIO[,TEST_AUDIO...] TRAIN_EP [TRAIN_EP ...]
//   CLIPDIR/<ep>/{narrator,other}/*.wav as written by tools/voice_clips.py
//   Trains once, then scores each test audio; each OUTJSON gets
//   {"windows": [[start, end, pNarrator], ...], "trainSeconds": ..., ...}
import AVFoundation
import CreateML
import CoreML
import Foundation
import SoundAnalysis

let args = CommandLine.arguments
guard args.count >= 5 else {
    print("usage: voicemodel CLIPDIR OUTJSON TEST_AUDIO TRAIN_EP [TRAIN_EP ...]"); exit(1)
}
let clipDir = URL(fileURLWithPath: args[1])
let outURLs = args[2].split(separator: ",").map { URL(fileURLWithPath: String($0)) }
let testAudios = args[3].split(separator: ",").map { URL(fileURLWithPath: String($0)) }
guard outURLs.count == testAudios.count else { print("OUTJSON and TEST_AUDIO lists differ in length"); exit(1) }
let trainEps = Array(args[4...])

var data: [String: [URL]] = ["narrator": [], "other": []]
for ep in trainEps {
    for label in data.keys {
        let d = clipDir.appendingPathComponent(ep).appendingPathComponent(label)
        let files = (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? []
        data[label]! += files.filter { $0.pathExtension == "wav" }
    }
}
print("training clips: narrator \(data["narrator"]!.count), other \(data["other"]!.count)")

var t0 = Date()
// Options from the environment: VM_CLASSIFIER = mlp (default) or logistic; VM_ITER (default 50).
let env = ProcessInfo.processInfo.environment
let iters = Int(env["VM_ITER"] ?? "") ?? 50
let classifierType: MLSoundClassifier.ModelParameters.ClassifierType =
    env["VM_CLASSIFIER"] == "logistic" ? .logisticRegressor : .multilayerPerceptron(layerSizes: [])
var params = MLSoundClassifier.ModelParameters(validation: .none, maxIterations: iters, overlapFactor: 0.5)
if env["VM_CLASSIFIER"] != nil {
    params.algorithm = .transferLearning(featureExtractor: .audioFeaturePrint(type: .sound, revision: 1), classifier: classifierType)
}
print("classifier \(env["VM_CLASSIFIER"] ?? "default"), iterations \(iters)")
let classifier = try MLSoundClassifier(trainingData: .filesByLabel(data), parameters: params)
let trainTime = Date().timeIntervalSince(t0)
print(String(format: "trained in %.1f s, training accuracy %.1f%%", trainTime,
             (1 - classifier.trainingMetrics.classificationError) * 100))

// Score the whole test episode in overlapping windows.
final class Collector: NSObject, SNResultsObserving {
    var windows: [[Double]] = []
    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        let p = r.classification(forIdentifier: "narrator")?.confidence ?? 0
        let s = r.timeRange.start.seconds
        windows.append([s, s + r.timeRange.duration.seconds, p])
    }
}
for (testAudio, outURL) in zip(testAudios, outURLs) {
    t0 = Date()
    let request = try SNClassifySoundRequest(mlModel: classifier.model)
    request.overlapFactor = 0.5
    let analyzer = try SNAudioFileAnalyzer(url: testAudio)
    let collector = Collector()
    try analyzer.add(request, withObserver: collector)
    analyzer.analyze()
    let scoreTime = Date().timeIntervalSince(t0)
    print(String(format: "%@: scored %d windows in %.1f s", testAudio.lastPathComponent, collector.windows.count, scoreTime))
    let out: [String: Any] = ["windows": collector.windows, "trainSeconds": trainTime,
                              "scoreSeconds": scoreTime, "trainEpisodes": trainEps]
    try JSONSerialization.data(withJSONObject: out).write(to: outURL)
}
