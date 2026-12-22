import AVFoundation
import Foundation

/**
 * xiaozhi-pcm-audio — iOS 原生 PCM 采集与播放（Swift 混编）
 *
 * 设计对齐 Android 侧：上层（蒸汽模式的 js）只看到一组同步函数，
 * 采集节奏由 js 侧 setInterval 驱动（pcmRead 非阻塞），播放由 pcmWrite 灌帧。
 *
 * 重要：采集和播放必须共用一个 AVAudioEngine。
 * 之前是各建一个 engine，startAudio 先启动播放、再启动采集，而采集里重新
 * setCategory/setActive 配置 AVAudioSession，会把已在运行的播放 engine 打断，
 * 采集 inputNode 的 tap 也跟着拿不到数据 —— 现象就是 WS 连上了、本地提示
 * 显示了，但说话一帧都发不出去。单一 engine 从根上避免这个冲突。
 *
 * 链路：
 *   上行：麦克风(inputNode tap) -> AVAudioConverter -> 16k/mono/Int16 -> 环形缓冲 -> pcmRead -> js
 *   下行：js pcmWrite(裸 PCM) -> AVAudioPCMBuffer -> AVAudioPlayerNode -> 扬声器
 */
public class PcmAudioNative {

    public static let shared = PcmAudioNative()
    private init() {}

    // 单一音频引擎：采集 tap 和播放节点都挂在这一个 graph 上。
    private var engine: AVAudioEngine?

    // MARK: - 采集状态
    private var captureConverter: AVAudioConverter?
    private var tapInstalled: Bool = false
    private var capturing: Bool = false
    private var captureRate: Double = 16000
    private var captureFrameBytes: Int = 1920

    // 采集环形缓冲：音频线程写，js 线程读，必须加锁
    private let captureLock = NSLock()
    private var captureBuf = Data()
    private var peakValue: Int32 = 0
    // 缓冲上限 3 秒（16k/16bit/mono ≈ 96KB）。js 侧定时器被系统挂起（后台、锁屏）时兜底，
    // 否则 tap 还在按实时速率写，缓冲会随通话时长无限涨，最后吃爆内存。
    private let captureBufLimit: Int = 96000

    // 失败原因：Swift 的 print 走 stdout，App 内日志面板抓不到，
    // 上层只能看到一个 false，无法区分是权限、会话、格式还是引擎的问题。
    // 这里把原因留在内存里，由 captureDiag() 带回 js 侧一起打印。
    private var captureFailReason: String = ""
    // 启动时读到的硬件格式（采样率/声道），只做诊断输出，不参与 installTap
    private var captureHwDesc: String = ""
    private var playFailReason: String = ""
    private var lastSessionError: String = ""
    private var lastEngineError: String = ""
    // 上一次 overrideOutputAudioPort 的结果。以前用 try? 吞掉了，出问题永远查不到，
    // 现在留档进诊断串：ovr=ok / ovr=err 域#码。
    private var overrideDesc: String = ""
    // session 是否已经按 playAndRecord/voiceChat 激活过。
    // setActive 会让正在运行的 AVAudioEngine 自动 stop，所以只有第一次才做，
    // 否则播放器刚起来就被自己重新激活打停（真机日志 engine=false 就是这么来的）。
    private var sessionReady: Bool = false
    // 语音处理（VPIO）是否已经打开。这是回声消除（AEC）的唯一开关。
    //
    // 必须说清楚一件事：AVAudioSession 的 mode 只是「告诉系统这次通话的用途」，
    // 它并不会把 AVAudioEngine 的 inputNode 换成 VoiceProcessingIO。
    // 默认情况下 inputNode 走的是 RemoteIO —— 纯采集，没有任何回声消除。
    // 所以 voiceChat / videoChat 模式下「应该自带 AEC」这个假设是错的，
    // 真机表现就是：外放/听筒的 TTS 被麦克风原样拾起来，当成用户说话上传给服务端，
    // 服务端 ASR 识别出自己刚说的话，于是自问自答。
    // 打开 VPIO 之后，系统会用「正在播放的输出」作为参考信号做自适应滤波，
    // 把麦克风里的这部分回声减掉，这才是真正的 AEC。
    private var voiceProcessingReady: Bool = false
    // 打开 VPIO 的结果，进诊断串：vp=on / vp=err 域#码 / vp=off
    private var vpDesc: String = "off"

    // 保住最近一帧 Data 的强引用，避免边界竞态（UTS 侧 fromData 内存共享前不被释放）
    private var readHold: Data = Data()

    // MARK: - 播放状态
    private var playNode: AVAudioPlayerNode?
    // 源格式：服务端下行的裸 PCM（hello 回显采样率，当前 24000 / 16bit）
    private var playFormat: AVAudioFormat?
    // 目标格式：mainMixer 的真实输入格式（跟随系统/硬件采样率）
    private var playDestFormat: AVAudioFormat?
    // 24000 -> 硬件采样率，voiceChat 下两者通常不等
    private var playConverter: AVAudioConverter?
    private var playing: Bool = false
    private var playedBytes: Int64 = 0
    private var failedWrites: Int64 = 0
    private var playRate: Double = 24000
    private var playChannels: UInt32 = 1
    // 写入过的输出峰值（float32 buffer 的实际幅度，归一到 0~32000）。
    // 「写了数据但没声音」时靠它区分两种情况：
    // outpk=0 → 转换出来就是静音（声道/格式问题）；outpk>0 → 数据有声，问题在输出路由或音量。
    private var playPeak: Int32 = 0
    // 真正播放完的 buffer 数（completionHandler 回调次数）。
    // 这是「数据有没有被输出端消费」的唯一硬证据：
    // bufs 一直不涨而 wrote 在涨 → buffer 只进队列没被渲染，声音自然出不来。
    private var playedBufs: Int64 = 0
    // 看门狗状态：上次看到的 bufs、连续多少帧没涨、已经强制重启过几次。
    // 引擎的渲染线程死掉时 isRunning 和 isPlaying 都还报 true，只能靠 bufs 不动来发现。
    private var lastBufsSeen: Int64 = 0
    private var staleWrites: Int = 0
    private var watchdogRestarts: Int = 0
    // 重放缓冲：只在一帧都还没真正播出去（playedBufs == 0）时保留已写入的 PCM。
    //
    // 第一张播放图建出来渲染线程往往是死的，排进去的 buffer 一条都不会被渲染；
    // 看门狗拆掉重建时那些 buffer 连同节点一起被 detach 掉，等于把第一句话开头
    // 整段吃掉（真机就是「前几个字听不到」）。有了这份缓冲，重建后按原顺序重放，
    // 一帧都不丢。一旦 playedBufs 涨起来就说明图是活的，缓冲立刻清空，之后不再占用内存。
    private var pendingReplay: [Data] = []
    // 正在重放：这期间 doWrite 不能再触发看门狗，否则重放一批就自己把自己重建掉
    private var replaying: Bool = false
    // 诊断：在 mainMixerNode 的输出总线上挂一个 tap，直接测「混音之后」的信号。
    //
    // outpk 只能证明「转换出来的 buffer 里有声音」，证明不了这段声音有没有进到 mixer 输出。
    // mxpk 才是分界线：
    //   outpk>0 且 mxpk=0  → 断在 player -> mixer 这一段
    //   mxpk>0            → 声音已经到 mixer 输出了，问题在 mixer 之后或系统层
    // mxn 是 tap 被调用的次数：一直是 0 说明 mixer 根本没有被下游拉起来渲染，
    // 也就是 mixer -> outputNode 那条连接是死的。
    private var mixerPeak: Int32 = 0
    private var mixerTapCount: Int64 = 0
    private var mixerTapped: Bool = false

    // MARK: - 权限

    public static func hasPermission() -> Bool {
        return AVAudioSession.sharedInstance().recordPermission == .granted
    }

    public static func requestPermission() {
        // 异步弹框，结果由 js 侧轮询 hasPermission 获取（和 Android 侧策略一致）
        AVAudioSession.sharedInstance().requestRecordPermission { _ in }
    }

    // MARK: - 会话 / 引擎

    private func sharedEngine() -> AVAudioEngine {
        if let e = engine { return e }
        let e = AVAudioEngine()
        engine = e
        return e
    }

    // voiceChat / videoChat 都走系统的语音处理通路（自带 AEC），避免外放声音回灌麦克风
    // 变成自问自答。采集和播放都走这里，配置幂等，不会互相打断。
    //
    // 为什么用 videoChat 而不是 voiceChat（真机实测结论）：
    //   voiceChat 是「手持通话」语义，系统默认把输出送到听筒（receiver）。
    //   真机上 overrideOutputAudioPort(.speaker) 打上去之后，只要 IO 被重配一次
    //   （引擎 stop/start、切路由）就会被系统回退成听筒，表现为「有声音但从听筒出来」。
    //   videoChat 是「免提会议」语义，默认输出就是扬声器，且同样带 AEC，
    //   不需要依赖那个会被回退的 override。
    //
    // 这里绝对不能校验 recordPermission。播放（下行 TTS）本身不需要麦克风权限，
    // 而 js 侧 startAudio 的顺序是「先起播放器 -> 再申请权限」。一旦在这里挡权限，
    // 首次启动就会死锁：播放器创建失败 -> startAudio 提前 return -> 权限框永不弹出
    // -> 采集永不启动 -> 表现为「WS 接通了但说话没反应」。
    // 权限校验放在 doStartCapture 里，只有采集才需要。
    private func configureSession() -> Bool {
        // 已经激活过就直接返回：重复 setCategory/setActive 都会让运行中的
        // AVAudioEngine 停下（引擎跟着 session 配置变化走），播放器会被自己打停。
        if sessionReady { return true }
        do {
            let s = AVAudioSession.sharedInstance()
            if s.category != .playAndRecord || s.mode != .videoChat {
                try s.setCategory(.playAndRecord, mode: .videoChat,
                                  options: [.defaultToSpeaker, .allowBluetooth])
            }
            // 采样率必须钉死一个值。
            // 真机日志：打开 VPIO 之后 inputNode 报 48000/1，而 outputNode 报 44100/2，
            // 输入输出采样率不一致 —— 语音处理单元（VPIO）要求两端同率，
            // 不同率时它不会报错，只会把输出渲染成静音（mxpk=0、bufs 卡住不动）。
            // 这是 iOS 上 playAndRecord 会话的已知行为：不指定时扬声器侧可能落到 44100。
            try s.setPreferredSampleRate(48000)
            try s.setActive(true)
            sessionReady = true
            lastSessionError = ""
            return true
        } catch {
            // 原因必须留档，别只 print（Swift 的 print 走 stdout，App 内日志面板抓不到）
            let nse = error as NSError
            sessionReady = false
            lastSessionError = "\(nse.domain)#\(nse.code) \(nse.localizedDescription)"
            print("[pcm-ios] 音频会话配置失败: \(error)")
            return false
        }
    }

    // 打开语音处理 IO（VoiceProcessingIO）——回声消除的唯一开关。
    //
    // 为什么必须显式开：AVAudioEngine 的 inputNode 默认是 RemoteIO，只采集不做任何
    // 回声消除。mode 设成 voiceChat/videoChat 只是告诉系统「这是通话」，
    // 并不会替换 IO 单元。所以之前「外放/听筒的 TTS 被麦克风拾起来又上传」——
    // 那不是重复开录音，而是同一路采集里混进了播放的声音，AEC 从来没生效过。
    //
    // 约束（都必须遵守，否则会抛异常或格式错乱）：
    //   1. 只能在引擎停止状态下调用；
    //   2. 必须在 attach/connect/installTap 之前调用（它会改变 inputNode 的格式）；
    //   3. 会话必须是 playAndRecord 且已 setActive。
    private func prepareVoiceProcessing() -> Bool {
        if voiceProcessingReady { return true }
        // tap 已经装在 inputNode 上时不能切 IO 类型（会抛 ObjC 异常，Swift 抓不住）。
        // 正常时序里播放器先起、采集后起，走不到这个分支；只有「上次打开失败」才会到这里。
        if tapInstalled { vpDesc = "skip(tap)"; return false }
        let e = sharedEngine()
        if e.isRunning { e.stop() }
        do {
            try e.inputNode.setVoiceProcessingEnabled(true)
            voiceProcessingReady = true
            vpDesc = "on"
            // VPIO 切换后 IO 需要一点点时间才稳定，立刻 start 容易拿到 -10875
            // （CannotDoInCurrentContext）。这里让出 60ms，restartEngine 里还有 3 次重试兜底。
            Thread.sleep(forTimeInterval: 0.06)
            return true
        } catch {
            let nse = error as NSError
            voiceProcessingReady = false
            vpDesc = "err \(nse.domain)#\(nse.code)"
            print("[pcm-ios] 打开语音处理(AEC)失败: \(error)")
            // 失败不阻断通话：没有 AEC 最多是回声干扰，总比完全没声音好。
            return false
        }
    }

    // graph 改动（attach/connect/installTap）后必须重启 engine 才生效。
    //
    // 首次 setActive 之后立刻 start 有机会拿到 -10875（CannotDoInCurrentContext）：
    // 会话刚激活、IO 硬件还没就绪，这次 start 会被拒。隔一小会儿重试基本都能起来，
    // 别让一次抖动就把整条音频链路判死（真机上偶发过一次，整个通话就没声音了）。
    private func restartEngine() -> Bool {
        let e = sharedEngine()
        var last = ""
        for attempt in 1...3 {
            do {
                if e.isRunning { e.stop() }
                try e.prepare()
                try e.start()
                playNode?.play()
                lastEngineError = ""
                return true
            } catch {
                let nse = error as NSError
                last = "\(nse.domain)#\(nse.code) \(nse.localizedDescription)"
                print("[pcm-ios] 引擎启动失败(第\(attempt)次): \(error)")
                if attempt < 3 { Thread.sleep(forTimeInterval: 0.12) }
            }
        }
        lastEngineError = last
        return false
    }

    // 只保证引擎在跑，不做 stop。采集/写入路径都用它自愈。
    private func ensureEngineRunning() -> Bool {
        let e = sharedEngine()
        if e.isRunning { return true }
        do {
            try e.prepare()
            try e.start()
            playNode?.play()
            lastEngineError = ""
            return true
        } catch {
            // 来电、其他 App 抢占、切后台回来时 session 会被系统 deactivate，
            // 此时 engine 起不来。重新激活一次再试，否则整通电话从此静音且没有报错。
            try? AVAudioSession.sharedInstance().setActive(true)
            do {
                try e.prepare()
                try e.start()
                playNode?.play()
                lastEngineError = ""
                return true
            } catch {
                let nse = error as NSError
                lastEngineError = "\(nse.domain)#\(nse.code) \(nse.localizedDescription)"
                print("[pcm-ios] 引擎启动失败: \(error)")
                return false
            }
        }
    }

    // 采集/播放都停了才真正停引擎，别在单边 stop 时停，否则会掐断另一边。
    private func maybeStopEngine() {
        if !capturing && !playing, let e = engine, e.isRunning {
            e.stop()
        }
    }

    // MARK: - 采集

    /// 入参用 NSNumber：UTS 的 number 编译到 Swift 边界即 NSNumber，
    /// 若这里声明 Int 会报 "cannot convert NSNumber to Int"。内部 .intValue 转回 Int。
    public static func startCapture(_ sampleRate: NSNumber, _ frameBytes: NSNumber) -> Bool {
        return shared.doStartCapture(sampleRate.intValue, frameBytes.intValue)
    }

    private func doStartCapture(_ sampleRate: Int, _ frameBytes: Int) -> Bool {
        if capturing { return true }
        // 每次尝试都先清空上次的原因，避免上层拿到过期信息
        captureFailReason = ""
        // 采集必须要有麦克风权限。没权限就明确失败，js 侧会提示「麦克风打不开」，
        // 不要带着无声输入硬跑，那样只会表现成「连上了但服务端一句都识别不出来」。
        guard AVAudioSession.sharedInstance().recordPermission == .granted else {
            captureFailReason = "没有麦克风权限"
            print("[pcm-ios] 无录音权限，采集不启动")
            return false
        }
        guard configureSession() else {
            captureFailReason = "音频会话激活失败 \(lastSessionError)"
            return false
        }

        let e = sharedEngine()

        // 先停引擎，再去碰 inputNode。
        // 运行中访问 inputNode / 装 tap 会触发 I/O 重新配置，AVAudioEngine 会自己 stop，
        // 真机日志里 engine=false 就是这一步留下的，而且停完再读格式必然是 0。
        if e.isRunning { e.stop() }
        let input = e.inputNode

        // 旧 tap 必须先卸掉才能切换 IO 类型：inputNode 上装着 tap 时调
        // setVoiceProcessingEnabled 会抛 ObjC 异常（Swift 的 do-catch 抓不住）。
        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        // 打开 AEC。播放器那条路径一般已经开过，这里幂等返回。
        // 顺序很关键：必须在下面对 inputNode 取格式、装 tap 之前完成，
        // 因为切到 VPIO 会改变 inputNode 的采样率和声道数。
        _ = prepareVoiceProcessing()

        // 硬件格式不能问 inputNode：
        // voiceChat 模式下它经常报 0Hz，声道数报的也是硬件能力（2）而不是会话实际用的（1），
        // 真机 err=输入格式无效 rate=0.0 ch=2 就是读到它。
        // AVAudioSession 的 sampleRate / inputNumberOfChannels 才是激活后的真实值。
        // 注意类型：AVAudioSession.sampleRate 是 Double，inputNumberOfChannels 是 Int，
        // 而 AVAudioFormat.channelCount / AVAudioChannelCount 是 UInt32。
        // 混着用会编译不过（云打包报 cannot assign 'AVAudioChannelCount' to type 'Int'），
        // 所以这里统一用 Int 算，最后一步再显式转成 AVAudioChannelCount。
        let session = AVAudioSession.sharedInstance()
        var hwRate: Double = session.sampleRate
        var hwChs: Int = session.inputNumberOfChannels
        // inputNode 只有在给出有效值时才采信：部分机型它是对的，且更贴近实际路由
        let nodeFmt = input.outputFormat(forBus: 0)
        if nodeFmt.sampleRate > 0, nodeFmt.channelCount > 0 {
            hwRate = nodeFmt.sampleRate
            hwChs = Int(nodeFmt.channelCount)
        }
        if hwRate <= 0 { hwRate = 48000 }
        if hwChs <= 0 { hwChs = 1 }
        // 这两个值只用于诊断输出，不再拿去构造 installTap 的格式（原因见下面 installTap 那段）
        captureHwDesc = "\(Int(hwRate))/\(hwChs)"

        // 目标格式：16bit 小端 PCM / 单声道 / 上行采样率（服务端 VAD/ASR 按 16k）
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: Double(sampleRate),
                                         channels: 1,
                                         interleaved: true) else {
            captureFailReason = "目标格式创建失败 \(sampleRate)Hz/1ch/Int16"
            return false
        }

        captureLock.lock()
        captureBuf.removeAll()
        peakValue = 0
        captureLock.unlock()

        // 引擎在进函数时就已经停了（见上面），这里直接改 graph：
        // 装 tap -> 重启。装 tap 时引擎必须是停止状态，否则会抛异常。
        // 旧 tap 已在函数开头卸掉（切 VPIO 之前必须卸）。
        // 转换器在 tap 回调里按「真实硬件格式」惰性创建，这里先清空
        self.captureConverter = nil

        // installTap 在音频线程回调：硬件格式 -> 目标格式 -> 追加进环形缓冲
        // bufferSize 取 1024 而不是 4096：48k 下 4096 帧等于 85ms，加上 js 侧 20ms 轮询，
        // 上行一帧要凑到 100ms 才发得出去，说话起头会明显滞后。1024 约 21ms，接近轮询节奏。
        //
        // format 必须传 nil（= 沿用节点自己的输出格式）。
        // 绝不能传我们推出来的格式：只要采样率和硬件实际值差一点，
        // installTap 内部就抛 NSException（format.sampleRate == hwFormat.sampleRate 断言失败），
        // NSException 不是 Swift Error，do-catch 抓不住，表现是整个 App 直接崩。
        // 真实格式在回调的 buffer.format 里，拿它建转换器最可靠。
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            guard let self = self else { return }

            // 按 tap 回调 buffer 的真实格式建转换器；格式变了（切路由/插拔耳机）就重建
            let srcFmt = buffer.format
            var conv = self.captureConverter
            if conv == nil
                || conv!.inputFormat.sampleRate != srcFmt.sampleRate
                || conv!.inputFormat.channelCount != srcFmt.channelCount {
                conv = AVAudioConverter(from: srcFmt, to: target)
                self.captureConverter = conv
                if conv == nil {
                    self.captureFailReason = "采集转换器创建失败 hw=\(Int(srcFmt.sampleRate))/\(srcFmt.channelCount)"
                    print("[pcm-ios] 采集转换器创建失败 hw=\(srcFmt.sampleRate)/\(srcFmt.channelCount)")
                    return
                }
            }
            guard let conv = conv else { return }
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8192) else { return }
            var convErr: NSError?
            // 关键：inputBlock 在一次 convert 里只允许返回一次 buffer。
            // 之前无条件每次都回同一个 buffer，重采样时 converter 会多次拉取输入，
            // 同一块数据被反复喂进去，产出的 PCM 错乱，服务端 ASR 识别不出来。
            var consumed = false
            let status = conv.convert(to: out, error: &convErr) { _, outStatus in
                if consumed {
                    outStatus.pointee = AVAudioConverterInputStatus.noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = AVAudioConverterInputStatus.haveData
                return buffer
            }
            if status == .error { return }
            let frames = Int(out.frameLength)
            guard frames > 0, let ch = out.int16ChannelData else { return }

            // 峰值：静音监测用（<20 视为没声音）
            var mx: Int32 = 0
            for i in 0..<frames {
                let v = Int32(ch[0][i])
                let a = v < 0 ? -v : v
                if a > mx { mx = a }
            }

            let bytes = Data(bytes: UnsafeRawPointer(ch[0]), count: frames * 2)
            self.captureLock.lock()
            self.captureBuf.append(bytes)
            // 超上限就丢掉最旧的：宁可丢一段旧音频，也不能让缓冲无界增长
            let over = self.captureBuf.count - self.captureBufLimit
            if over > 0 { self.captureBuf.removeFirst(over) }
            if mx > self.peakValue { self.peakValue = mx }
            self.captureLock.unlock()
        }
        tapInstalled = true

        // 上面已经 stop 过，这次 start 会让刚装好的 tap 生效
        guard restartEngine() else {
            captureFailReason = "引擎启动失败 \(lastEngineError)"
            input.removeTap(onBus: 0)
            tapInstalled = false
            self.captureConverter = nil
            return false
        }

        self.captureRate = Double(sampleRate)
        self.captureFrameBytes = frameBytes
        self.capturing = true
        return true
    }

    public static func stopCapture() {
        shared.doStopCapture()
    }

    private func doStopCapture() {
        if let e = engine, tapInstalled {
            e.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        captureConverter = nil
        capturing = false
        captureLock.lock()
        captureBuf.removeAll()
        peakValue = 0
        captureLock.unlock()
        maybeStopEngine()
    }

    /// 非阻塞读一帧；数据不足返回 nil。
    /// 返回 Swift 原生 Data（而非 ArrayBuffer），由 index.uts 侧 ArrayBuffer.fromData 转换，
    /// 把跨语言类型边界集中在 UTS 层，混编层只碰 Foundation 类型，最稳。
    public static func read() -> Data? {
        return shared.doRead(shared.captureFrameBytes)
    }

    private func doRead(_ frameBytes: Int) -> Data? {
        captureLock.lock()
        defer { captureLock.unlock() }
        if captureBuf.count < frameBytes { return nil }
        let chunk = captureBuf.prefix(frameBytes)
        let data = Data(chunk)
        captureBuf.removeFirst(frameBytes)
        readHold = data
        return data
    }

    /// 返回 NSNumber 而非 Int：UTS 侧接口是 number，Swift 边界需回传 NSNumber。
    /// 读取即清零：返回「上次查询以来」的峰值。
    /// 不清零的话峰值一旦被说过话抬上去就永远挂着，静音判断和诊断输出都会被历史值骗。
    public static func peak() -> NSNumber {
        let p = shared.captureLock
        p.lock()
        let v = shared.peakValue
        shared.peakValue = 0
        p.unlock()
        return NSNumber(value: Int(v))
    }

    // MARK: - 播放

    public static func startPlayer(_ sampleRate: NSNumber, _ channels: NSNumber) -> Bool {
        return shared.doStartPlayer(sampleRate.intValue, channels.intValue)
    }

    private func doStartPlayer(_ sampleRate: Int, _ channels: Int) -> Bool {
        playFailReason = ""
        overrideDesc = ""
        let ch = channels == 2 ? UInt32(2) : UInt32(1)

        // 已经起过播放器：只有「采样率、声道都没变」且「引擎还在跑」才复用。
        // 原来直接 return true 是错的：服务端 hello 回显的采样率可能和默认值不同，
        // 或引擎被系统打断过，这时复用的还是旧节点，表现为变调、或者干脆没声。
        if playing {
            if Int(playRate) == sampleRate, playChannels == ch,
               let running = engine, running.isRunning {
                return true
            }
            doStopPlayer()
        }

        guard configureSession() else {
            playFailReason = "音频会话激活失败 \(lastSessionError)"
            return false
        }

        // 必须在读 mixer/output 格式之前打开 VPIO：它会把 IO 换成语音处理通路，
        // 采样率和声道都会变。开完之后再读，拿到的才是最终生效的格式。
        _ = prepareVoiceProcessing()

        let e = sharedEngine()

        // 源格式 = 服务端下发的裸 PCM（24000/Int16）。只用来描述数据，绝不拿去 connect。
        guard let srcFmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: Double(sampleRate),
                                         channels: ch,
                                         interleaved: ch > 1) else {
            playFailReason = "源格式创建失败 \(sampleRate)/\(ch)"
            return false
        }

        // 目标格式必须是「mixer 真正接受的格式」：float32、非交织、采样率与 mixer 一致。
        //
        // 这里是 -10868 的唯一来源，必须说清楚：
        // AVAudioMixerNode 的输入总线只接受 pcmFormatFloat32 的非交织格式。
        // 旧代码把 Int16/24000 的源格式直接 connect 到 mixer，引擎内部调用
        // [[busArray objectAtIndexedSubscript:] setFormat:format:error:] 返回 false，
        // 抛 NSException（-10868 FormatNotSupported）。NSException 不是 Swift Error，
        // do-catch 抓不住，直接穿到 UTS 变成「音频启动失败 method call failed...」。
        //
        // 采样率也不能自己拍：mainMixer 在 engine 启动前可能返回 0Hz（尤其 voiceChat
        // 模式下输出采样率是 16000/24000/48000 之一，各机型不同），所以逐级兜底取。
        var rate = e.mainMixerNode.inputFormat(forBus: 0).sampleRate
        if rate <= 0 { rate = e.mainMixerNode.outputFormat(forBus: 0).sampleRate }
        if rate <= 0 { rate = e.outputNode.inputFormat(forBus: 0).sampleRate }
        if rate <= 0 { rate = AVAudioSession.sharedInstance().sampleRate }
        guard rate > 0 else {
            playFailReason = "输出采样率无效（mixer/output/session 都返回 0）"
            print("[pcm-ios] 输出采样率无效，播放器不启动")
            return false
        }
        // 目标格式：float32 非交织（mixer 输入总线只接受这个），声道固定单声道。
        //
        // 声道数千万不要按 mixer 输出声道数（常见 2）去建：
        // 那样 AVAudioConverter 要做 1 -> 2 的声道数变化，产出的 buffer
        // frameLength 正常、状态也不是 error，但样本全是 0 ——
        // 不报错、failedWrites 也不涨，现象正是「wrote 一路涨、一点声音都没有」。
        // 上混交给 mixer 自己做，它有完整的声道映射。
        guard let dstFmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else {
            playFailReason = "播放目标格式创建失败 rate=\(rate)"
            print("[pcm-ios] 播放目标格式创建失败 rate=\(rate)")
            return false
        }

        guard let converter = AVAudioConverter(from: srcFmt, to: dstFmt) else {
            playFailReason = "播放转换器创建失败 src=\(sampleRate)/\(ch) dst=\(rate)/1"
            print("[pcm-ios] 播放采样率转换器创建失败 src=\(sampleRate)/\(ch) dst=\(rate)/1")
            return false
        }

        // 改 graph（attach/connect）必须在引擎停止状态下做，运行中改会抛异常
        if e.isRunning { e.stop() }

        let node = AVAudioPlayerNode()
        e.attach(node)
        // 显式传 dstFmt（float32 非交织单声道）：mixer 的输入总线接受这个格式，
        // 上混到硬件声道由 mixer 内部完成，不需要我们自己做 1->2 转换。
        e.connect(node, to: e.mainMixerNode, format: dstFmt)

        self.playNode = node
        self.playFormat = srcFmt
        self.playDestFormat = dstFmt
        self.playConverter = converter
        self.playRate = Double(sampleRate)
        self.playChannels = ch
        self.playedBytes = 0
        self.failedWrites = 0
        self.playPeak = 0
        self.playedBufs = 0
        self.lastBufsSeen = 0
        self.staleWrites = 0
        self.watchdogRestarts = 0
        // 新图是新的开始：重放缓冲由调用方（看门狗）在重建前自己留好副本
        self.pendingReplay.removeAll()
        self.replaying = false
        self.mixerPeak = 0
        self.mixerTapCount = 0
        // 显式拉满两级音量：默认值本来就是 1.0，但 voiceChat 模式下 mixer 的输出
        // 有可能被系统按「通话」音量压过，这里写死排除掉这个变量。
        node.volume = 1.0
        e.mainMixerNode.outputVolume = 1.0

        // 路由必须在引擎启动之前定下来。
        // overrideOutputAudioPort 会触发一次音频路由变更，而路由变更会把正在运行的
        // AVAudioEngine 打断；如果在 start 之后才调用，engine.isRunning 仍然报 true，
        // 但渲染线程已经死了 —— 现象就是 node=true / engine=true / 数据在写 / 没声音。
        //
        // 现在模式是 videoChat（默认外放），纯扬声器场景这一步是空操作；
        // 但蓝牙连着时 currentRoute 里没有 builtInSpeaker，旧代码就会调
        // overrideOutputAudioPort(.speaker) 硬抢回扬声器——这正是蓝牙首句丢字的根因。
        // 16:45 那版日志里 wd=1 / 重建前 54 个 buffer 被丢，就是这么来的。
        //
        // 原则：外部输出（蓝牙/耳机）一律不碰路由；只有纯听筒才切外放。
        // 结果记进诊断串（ovr=），能直接看到当前走的是哪条路由。
        let outs = AVAudioSession.sharedInstance().currentRoute.outputs
        // 只要当前路由上挂着任何非内置输出（蓝牙 HFP/A2DP/LE、有线耳机、CarPlay、USB），
        // 就绝对不能 overrideOutputAudioPort(.speaker)。
        // 这个 API 会强制把输出抢回扬声器并触发一次路由变更，而路由变更会打断
        // AVAudioEngine 的渲染线程：engine.isRunning/node.isPlaying 都还报 true，
        // 数据照写在排，但一个 buffer 都不渲染——看门狗 8 帧后拆掉重建，
        // 重建前写进去的那批 PCM 全丢，表现就是「首句开头被砍掉」。
        // Android 侧同类问题已验证：连蓝牙时抢路由必然出事。iOS 同一原则。
        let externalPorts = outs.filter {
            $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver
        }
        if !externalPorts.isEmpty {
            // 蓝牙/耳机场景：路由交给系统（setCategory 已带 .allowBluetooth），
            // 不碰 override。诊断串记下实际路由，方便核对是否真的走在蓝牙上。
            let types = externalPorts.map { $0.portType.rawValue }.joined(separator: ",")
            overrideDesc = "ext(\(types))"
        } else if outs.contains(where: { $0.portType == .builtInReceiver }) {
            // 纯听筒场景才需要切外放：戴耳机时听筒被堵住会完全没声。
            do {
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
                overrideDesc = "receiver->speaker"
            } catch {
                let nse = error as NSError
                overrideDesc = "err \(nse.domain)#\(nse.code)"
                print("[pcm-ios] 切换外放失败: \(error)")
            }
        } else {
            // 已经是内置扬声器，空操作
            overrideDesc = "skip"
        }

        // mixer -> outputNode 这条连接由 AVAudioEngine 自己建，这里不要手动重连。
        //
        // 之前为了修「数据在写但没声音」加过一次显式重连：
        //     e.connect(e.mainMixerNode, to: e.outputNode, format: nil)
        // 结果反而更糟。对 mixer 的输出总线做 connect 会重新协商格式，
        // 而它的输入总线（播放节点接在 0 号总线上）会被一起重置：
        // 真机日志里 bufs 涨到 62 就再也不动、mxpk 一直是 0（mixer 在渲染，但输出全零），
        // 播放节点照旧在 schedule，数据全进了没有下游的总线。
        // 现在 VPIO 在 graph 建立之前就开好了，输出格式在连接时已经有效，
        // 自动连接不会再有「按 0Hz 建出来」的问题，不需要这一手。

        // 诊断用的 mixer tap 已经去掉。
        // 它是为了区分「混音前有声、混音后没声」加的，但它本身是对 mixer 输出总线的
        // 又一次改动，而上一版 bufs 卡死、mxpk 恒为 0 正是发生在加了它之后。
        // 现在播放链路的判据已经够用：outpk（转换后有声）+ bufs（真的播完）
        // + rt（节点渲染时间）+ oform（输出节点格式）+ wd（看门狗）+ vp（AEC）。
        // 图越干净越容易出声，诊断字段先退回到这几个。

        // 所有 graph 改动都做完，最后才启动引擎
        var started = restartEngine()
        if !started, voiceProcessingReady, !tapInstalled {
            // 个别机型/路由下打开 VPIO 会让 start 一直失败（-10875 之类）。
            // 这时退回普通 IO 再试一次：没有回声消除只是回声干扰，
            // 整通电话没声音是硬故障，两害取其轻。诊断串里会留下 vp=off(retry)。
            try? e.inputNode.setVoiceProcessingEnabled(false)
            voiceProcessingReady = false
            vpDesc = "off(retry)"
            started = restartEngine()
        }
        if !started {
            playFailReason = "播放引擎启动失败 \(lastEngineError)"
            print("[pcm-ios] 播放引擎启动失败")
            // detach 前必须 stop：运行中的节点直接 detach 会抛异常
            node.stop()
            e.detach(node)
            self.playNode = nil
            return false
        }

        self.playing = true
        // restartEngine 里已经 play 过一次，这里再确认一次：
        // 「引擎已运行」和「节点在播」两个条件同时成立，buffer 才会真正被渲染。
        node.play()
        return true
    }

    /// 换采样率/声道重建播放器（服务端 hello 回显的采样率可能和默认值不同）
    public static func restartPlayer(_ sampleRate: NSNumber, _ channels: NSNumber) -> Bool {
        shared.doStopPlayer()
        return shared.doStartPlayer(sampleRate.intValue, channels.intValue)
    }

    /// 写入一帧裸 PCM；非阻塞，塞不下就丢（宁可丢也不卡 UI）
    /// 参数用 Swift 原生 Data（由 index.uts 侧 pcm.toData() 转换后传入，避免混编层类型歧义）
    public static func write(_ data: Data) {
        shared.doWrite(data)
    }

    private func doWrite(_ data: Data) {
        guard playing, let node = playNode, let srcFmt = playFormat,
              let dstFmt = playDestFormat, let converter = playConverter else { return }

        // 引擎可能被系统打断（来电、其他 App 抢占音频）。不检查的话 scheduleBuffer 会排进
        // 一个停着的引擎，数据只积压不出声，而且全程没有任何报错。
        if engine?.isRunning != true {
            guard ensureEngineRunning() else {
                failedWrites += 1
                return
            }
            node.play()
        } else if !node.isPlaying {
            // 引擎在跑、但播放节点被停了（引擎重启、路由变更都会把节点停掉）。
            // 节点停着的时候 scheduleBuffer 只进队列，一个都不会响，而且没有任何报错。
            node.play()
        }

        // 一旦有一帧真的播完（playedBufs 涨了），说明图是活的，重放缓冲立刻释放。
        // 放在这里清、不在 completionHandler 里清：completion 跑在音频线程上，
        // 和这行并发改同一个数组是数据竞争，宁可晚一帧再释放。
        if playedBufs > 0 && !pendingReplay.isEmpty {
            pendingReplay.removeAll()
        }

        // 看门狗：bufs 长时间不涨说明渲染线程已经死了，而这时 engine.isRunning 和
        // node.isPlaying 都还报 true，只看状态永远发现不了。
        //
        // 阈值分两档：还没播出去过任何一帧（playedBufs == 0）时收紧到 8 帧（约 0.5 秒），
        // 这段数据本来一帧都没被渲染，早重建只会更早出声、不亏任何内容（重建后会重放）；
        // 已经播过再卡住（playedBufs > 0）才用 20 帧的慢阈值，避免误判。
        // 真机日志里首帧图 bufs 一直是 0、wrote 却在涨，就是前者。
        let staleLimit = playedBufs == 0 ? 8 : 20
        if replaying {
            // 重放期间不计 stale，否则重放这一批会把自己又触发一次重建
        } else if playedBufs == lastBufsSeen {
            staleWrites += 1
            if staleWrites >= staleLimit, watchdogRestarts < 3 {
                staleWrites = 0
                let restarts = watchdogRestarts + 1
                // 只重启引擎（stop/prepare/start）救不回来：真机日志里 bufs 卡在 62、
                // mxpk=0，重启三次一下都没动。能救回来的只有「拆掉重建播放器」，
                // 这是之前用 JS 探针实测出来的唯一有效动作，这里改成同样的做法。
                // 第三次还不动就再降一级：先关掉 VPIO 再重建，
                // 排除「语音处理单元让输出静音」这一种可能。
                if restarts >= 3, voiceProcessingReady, !tapInstalled {
                    try? sharedEngine().inputNode.setVoiceProcessingEnabled(false)
                    voiceProcessingReady = false
                    vpDesc = "off(wd)"
                }
                let sr = Int(playRate)
                let chn = Int(playChannels)
                // 只有「一帧都还没播出去过」时才重放：这时 pendingReplay 里就是已经写进来的
                // 全部数据，重放不会重复。已经播过一部分再重建就不重放，否则会把播过的
                // 那段再放一遍。
                let replay : [Data] = playedBufs == 0 ? pendingReplay : []
                doStopPlayer()
                let ok = doStartPlayer(sr, chn)
                // doStartPlayer 会把计数归零，这里恢复累计值，避免无限重建
                watchdogRestarts = restarts
                playFailReason = ok ? "看门狗重建#\(restarts)" : "看门狗重建失败#\(restarts)"
                if ok {
                    replaying = true
                    for d in replay {
                        doWrite(d)
                    }
                    // 触发重建的当前这一帧还没排进过任何节点，重建成功后要跟着补排，
                    // 否则第一句会在重建点断掉 60ms。顺序必须是「先重放旧的、再补这一帧」。
                    doWrite(data)
                    replaying = false
                    lastBufsSeen = playedBufs
                    staleWrites = 0
                }
                // 旧节点已经拆了，这一帧不要再往旧节点排
                return
            }
        } else {
            lastBufsSeen = playedBufs
            staleWrites = 0
        }

        let chCount = Int(playChannels)
        let frames = data.count / (2 * chCount)
        guard frames > 0 else { return }

        // 1) 服务端裸 PCM 装成源格式 buffer（24000/Int16）
        guard let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFmt,
                                            frameCapacity: AVAudioFrameCount(frames)) else {
            failedWrites += 1
            return
        }
        srcBuf.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Void in
            guard let dstChannels = srcBuf.int16ChannelData, let srcBase = raw.baseAddress else { return }
            // srcFmt 只有两种形态：单声道非交织（ch=1）、多声道交织（ch=2）。
            // 两种都是把连续样本原样铺进去，所以统一 memcpy 到第 0 个指针。
            // 不能按 dstChannels[0]/[1] 分声道写——交织缓冲只有一个指针，
            // 访问 [1] 会越界，服务端回 2 声道时直接崩。
            memcpy(dstChannels[0], srcBase, data.count)
        }

        // 2) 转成硬件格式（24000 -> 48000 等）。重采样一次不一定转得完，
        // 所以循环到输入耗尽。只调一次的话每帧会少掉一部分样本，听感是断续、吞字。
        let ratio = dstFmt.sampleRate / srcFmt.sampleRate
        let cap = AVAudioFrameCount(Double(frames) * ratio) + 1024
        var fed = false
        var totalOut: AVAudioFrameCount = 0
        var rounds = 0
        while rounds < 4 {
            rounds += 1
            // 每轮必须新建 buffer：scheduleBuffer 只是把对象排进队列、不复制样本，
            // 复用同一个对象会在真正播放前被下一轮改写，播出来是错乱数据。
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: cap) else { break }
            var convErr: NSError?
            let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                if fed {
                    outStatus.pointee = AVAudioConverterInputStatus.noDataNow
                    return nil
                }
                fed = true
                outStatus.pointee = AVAudioConverterInputStatus.haveData
                return srcBuf
            }
            if status == .error { break }
            let got = outBuf.frameLength
            if got > 0 {
                // 统计输出 buffer 的真实幅度：转换出来到底有没有声音，只有这里能看出来
                if let fc = outBuf.floatChannelData {
                    var pk: Float = 0
                    var i = 0
                    let n = Int(got)
                    while i < n {
                        let v = abs(fc[0][i])
                        if v > pk { pk = v }
                        i += 16
                    }
                    let p = Int32(min(1.0, pk) * 32000.0)
                    if p > playPeak { playPeak = p }
                }
                // completionHandler 只在 buffer 真正播完时回调，
                // 它不涨就说明输出端根本没消费这些 buffer（只排队不出声）
                node.scheduleBuffer(outBuf, at: nil, options: []) { [weak self] in
                    self?.playedBufs += 1
                }
                totalOut += got
            }
            // 源数据喂完、输出也拿全了，没有下一轮可做
            if got == 0 || status == .inputRanDry || status == .endOfStream { break }
        }
        if totalOut == 0 {
            failedWrites += 1
            return
        }
        playedBytes += Int64(data.count)
        // 还没播出去过任何一帧，这一帧留档：万一看门狗要拆掉重建，靠它把开头重放出来。
        // 上限 100 帧（约 6 秒音频），一直不出声也不会无限涨。
        if playedBufs == 0 {
            pendingReplay.append(data)
            if pendingReplay.count > 100 {
                pendingReplay.removeFirst(pendingReplay.count - 100)
            }
        }
    }

    public static func stopPlayer() {
        shared.doStopPlayer()
    }

    private func doStopPlayer() {
        playNode?.stop()
        if let e = engine, let node = playNode {
            e.detach(node)
        }
        // 诊断 tap 也要卸掉：不卸的话下次 start 会重复 install，直接抛异常
        if mixerTapped, let e = engine {
            e.mainMixerNode.removeTap(onBus: 0)
            mixerTapped = false
        }
        playNode = nil
        playFormat = nil
        playDestFormat = nil
        playConverter = nil
        playing = false
        maybeStopEngine()
    }

    // MARK: - 诊断 / 兼容 Android 侧接口

    /// iOS 采集走 voiceChat 模式，天然带 AEC，这里无需切换，返回 true 表示已就绪
    public static func switchToVoiceComm() -> Bool {
        return true
    }

    /// iOS 不做采集源重建（硬件格式由 converter 统一处理），返回 true 表示无需重建
    public static func reopen(_ source: NSNumber) -> Bool {
        return true
    }

    public static func captureDiag() -> String {
        let s = shared
        s.captureLock.lock()
        let buffered = s.captureBuf.count
        s.captureLock.unlock()
        let running = s.engine?.isRunning == true ? "true" : "false"
        // 这里不输出 peak：peak() 是「读取即清零」的，两处都读会互相吃掉。
        // 峰值统一由 peak() 提供，diag 只报状态和积压量（buffered 长期不降说明 js 侧没在消费）。
        return "capturing=\(s.capturing) tap=\(s.tapInstalled) engine=\(running) vp=\(s.vpDesc) buffered=\(buffered) rate=\(Int(s.captureRate)) hw=\(s.captureHwDesc) err=\(s.captureFailReason)"
    }

    public static func playerDiag() -> String {
        let s = shared
        let running = s.engine?.isRunning == true ? "true" : "false"
        // node 是否真在播、系统音量、当前输出路由——「写了数据但没声音」全靠这三项区分：
        // node=false 是节点没 play；vol=0 是音量被静音键/音量键压掉；route=Receiver 是走了听筒。
        let nodePlaying = s.playNode?.isPlaying == true ? "true" : "false"
        let sess = AVAudioSession.sharedInstance()
        let route = sess.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        let vol = Int(sess.outputVolume * 100)
        // bufs 不涨 = buffer 只排队没被渲染；rt 是节点真实渲染时间，不涨同样是没在出声音。
        let rt = s.playNode?.lastRenderTime?.sampleTime ?? 0
        let nvol = Int((s.playNode?.volume ?? 0) * 100)
        let mvol = Int((s.engine?.mainMixerNode.outputVolume ?? 0) * 100)
        // 输出节点实际吃的格式：0Hz 说明输出链路根本没准备好（那 bufs 也不会涨）
        var oform = "nil"
        if let e = s.engine {
            let of = e.outputNode.inputFormat(forBus: 0)
            oform = "\(Int(of.sampleRate))/\(of.channelCount)"
        }
        return "playing=\(s.playing) engine=\(running) node=\(nodePlaying) md=\(sess.mode.rawValue) vp=\(s.vpDesc) route=\(route) ovr=\(s.overrideDesc) rate=\(Int(s.playRate)) ch=\(s.playChannels) vol=\(vol) outpk=\(s.playPeak) bufs=\(s.playedBufs) rt=\(rt) wd=\(s.watchdogRestarts) oform=\(oform) nvol=\(nvol) mvol=\(mvol) wrote=\(s.playedBytes)B fail=\(s.failedWrites) err=\(s.playFailReason)"
    }
}
