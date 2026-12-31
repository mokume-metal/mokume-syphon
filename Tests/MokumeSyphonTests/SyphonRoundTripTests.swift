// SPDX-FileCopyrightText: 2026 mokume-metal
// SPDX-License-Identifier: MIT

import Foundation
import Metal
import MokumeHost
import Syphon
import Testing
import mokume

@testable import MokumeSyphon

/// 送出したものが、**実際に受け手から見えて・同じ絵である**ことを見る。
///
/// 受け手のアプリを立ち上げずに済ませるため、同じプロセスの中で Syphon の
/// クライアントを繋いで受ける。外のアプリで見る確認 ([#438] の完了条件 1) を
/// 置き換えるものではないが、**壊れたときに気付ける唯一の自動検査**になる。
///
/// [#438]: https://github.com/mokume-metal/mokume/issues/438
@Suite(
    "Syphon への送出",
    .enabled(
        if: RenderDevice.isAvailable,
        "この世代のコマンド構造に対応した GPU が無い実行環境ではスキップする"),
    .serialized
)
struct SyphonRoundTripTests {

    /// 一面を 1 色で塗るだけのスケッチ。**受けた絵と突き合わせる相手**になる。
    final class FlatSketch: Sketch {
        static var settings: SketchSettings {
            SketchSettings(width: 64, height: 48, title: "syphon round trip")
        }
        var plugins: [any Plugin] { Self.declared }
        nonisolated(unsafe) static var declared: [any Plugin] = []

        func draw() {
            background(.display(red: 0.2, green: 0.6, blue: 0.9))
            fill(.display(red: 1, green: 0.3, blue: 0.1))
            circle(width / 2, height / 2, 20)
        }
    }

    // MARK: - 受け手から見える

    @Test("送出した絵が受け手から見え、組み込みの出口が出す絵と一致する")
    func published_frame_matches_builtin_outlet() throws {
        let plugin = SyphonPlugin(sending: "mokume test \(UUID().uuidString)")
        FlatSketch.declared = [plugin]
        defer { FlatSketch.declared = [] }

        try HeadlessRun.with(FlatSketch()) { runtime in
            // サーバーは最初の絵が届いたときに立つ (装置を渡された絵から取るため)。
            // **何フレーム目かは上流の都合で動く**ので回数では待たない (#26)
            //
            // 一覧からは探さない。Syphon の公示は自分のプロセスへ返ってこないので、
            // **同じプロセスで受けるときはサーバーの素性から直に繋ぐ** (別プロセスから
            // 一覧に現れることは Examples/SendHeadless で確かめている)
            let description = try #require(
                advanceUntilPublished(runtime) { plugin.sender?.serverDescription },
                "60 フレーム進めてもサーバーが立たない")

            let device = try #require(MTLCreateSystemDefaultDevice())
            let client = SyphonMetalClient(
                serverDescription: description, device: device, options: nil, newFrameHandler: nil)
            defer { client.stop() }

            // 繋いでから、届くまで進める
            var received: (width: Int, height: Int, bytes: [UInt8])?
            for _ in 0..<120 where received == nil {
                try runtime.advance()
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
                received = autoreleasepool { client.newFrameImage().map(Self.read) }
            }

            let arrived = try #require(received, "繋いだのに 1 枚も届かなかった")
            // 組み込みの出口が出す絵 (画像の書き出しと同じ道)
            let expected = try runtime.displayImage()

            #expect(arrived.width == expected.width)
            #expect(arrived.height == expected.height)
            // **バイト列そのものを #expect に渡さない。** 食い違ったときに数万個の数字が
            // 出力へ流れ、どこが違うのかがかえって読めなくなる。要約だけを比べる
            let mismatch = firstMismatch(arrived.bytes, expected.bytes)
            #expect(
                mismatch == nil,
                """
                受けた絵が組み込みの出口の絵と違う \
                (向き・成分の並び・出力段のどれかがずれている): \
                \(mismatch.map { "\($0.differing) バイトが不一致・最初は \($0.index) 番目" } ?? "")
                """)
        }
    }

    // MARK: - 1 枚に 2 つのフレームが混じらない

    /// 全面をフレームごとに白と黒で塗り替えるスケッチ。別のフレームの画素が混じれば必ず見分けが付く。
    final class FlickerSketch: Sketch {
        static var settings: SketchSettings {
            SketchSettings(width: 1920, height: 1080, title: "syphon flicker")
        }
        var plugins: [any Plugin] { Self.declared }
        nonisolated(unsafe) static var declared: [any Plugin] = []

        func draw() {
            let level: Float = Self.isWhite(frameCount) ? 1 : 0
            background(.display(red: level, green: level, blue: level))
        }

        static func isWhite(_ frame: Int) -> Bool { frame % 2 == 0 }
    }

    /// 出口へ配られたフレームの番号を控える。Syphon は番号を運ばないので、期待する色はここから知る。
    final class FrameLog: Outlet, Plugin {
        private(set) var frames: [Int] = []
        func receive(_ frame: OutputFrame) { frames.append(frame.frame) }
        func register(into registry: PluginRegistry) { registry.add(outlet: self) }
        func clear() { frames = [] }
    }

    @Test("動く絵を送っても、届いた 1 枚に別のフレームの画素が混じらない (#88)")
    func moving_picture_is_not_mixed_with_next_frame() throws {
        let plugin = SyphonPlugin(sending: "mokume test \(UUID().uuidString)")
        let log = FrameLog()
        FlickerSketch.declared = [plugin, log]
        defer { FlickerSketch.declared = [] }

        var checked = 0
        var mixed: [Int] = []
        try HeadlessRun.with(FlickerSketch()) { runtime in
            let description = try #require(
                advanceUntilPublished(runtime) { plugin.sender?.serverDescription },
                "60 フレーム進めてもサーバーが立たない")
            let device = try #require(MTLCreateSystemDefaultDevice())
            // 知らせは写しが終わった後に来る。`hasNewFrame` は IOSurface の世代を見ていて
            // 写しの終わりを意味しないので、読み始める合図には使わない
            let arrived = DispatchSemaphore(value: 0)
            let client = SyphonMetalClient(
                serverDescription: description, device: device, options: nil,
                newFrameHandler: { @Sendable _ in arrived.signal() })
            defer { client.stop() }
            Self.settle(arrived)

            // 1 度に配られるのは 0〜2 枚で、2 枚のときは知らせがどちらのものか決められない。
            // ちょうど 1 枚だった回だけを 120 回ぶん見る
            for _ in 0..<600 where checked < 120 {
                log.clear()
                try runtime.advance()
                guard log.frames.count == 1, let frame = log.frames.first else {
                    Self.settle(arrived)
                    continue
                }
                guard Self.wait(for: arrived) else { break }
                let expected: UInt8 = FlickerSketch.isWhite(frame) ? 255 : 0
                let stray = try autoreleasepool {
                    let texture = try #require(client.newFrameImage(), "知らせが来たのに絵が無い")
                    return Self.strayPixels(in: texture, expecting: expected)
                }
                if stray > 0 { mixed.append(frame) }
                checked += 1
            }
        }
        #expect(checked == 120, "120 枚のうち \(checked) 枚しか確かめられていない")
        #expect(
            mixed.isEmpty,
            "\(checked) 枚のうち \(mixed.count) 枚に別のフレームの画素が混じった: \(mixed)")
    }

    // MARK: - 長く回しても増えない

    @Test("長く回しても、サーバーと発行口を作り直さない")
    func long_run_keeps_one_server() throws {
        let plugin = SyphonPlugin(sending: "mokume test \(UUID().uuidString)")
        FlatSketch.declared = [plugin]
        defer { FlatSketch.declared = [] }

        try HeadlessRun.with(FlatSketch()) { runtime in
            for _ in 0..<300 { try runtime.advance() }

            #expect(plugin.sender?.resourcesMade == 1, "フレームごとに置き場を作り直している")
            #expect(
                plugin.sender?.failure == nil,
                "300 フレームの間に転んだ: \(plugin.sender?.failure ?? "")")
        }
    }

    // MARK: - 助け

    /// 新しいフレームの知らせを待つ。5 秒来なければ `false`。
    private static func wait(for arrived: DispatchSemaphore) -> Bool {
        let deadline = Date(timeIntervalSinceNow: 5)
        while Date() < deadline {
            if arrived.wait(timeout: .now()) == .success { return true }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.001))
        }
        return false
    }

    /// 送り終えたフレームの知らせが出そろうのを待ち、数え残しを捨てる。
    private static func settle(_ arrived: DispatchSemaphore) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        while arrived.wait(timeout: .now()) == .success {}
    }

    /// 間引いて拾った画素のうち、期待する明るさでないものの数。
    private static func strayPixels(in texture: any MTLTexture, expecting level: UInt8) -> Int {
        let rowBytes = texture.width * 4
        var row = [UInt8](repeating: 0, count: rowBytes)
        var stray = 0
        for y in stride(from: 0, to: texture.height, by: 8) {
            row.withUnsafeMutableBytes { destination in
                texture.getBytes(
                    destination.baseAddress!, bytesPerRow: rowBytes,
                    from: MTLRegionMake2D(0, y, texture.width, 1), mipmapLevel: 0)
            }
            for x in stride(from: 0, to: rowBytes, by: 32) where row[x] != level { stray += 1 }
        }
        return stray
    }

    /// 受けたテクスチャを、突き合わせられる形 (左上原点・RGBA の並び) にする。
    ///
    /// Syphon が抱えるのは BGRA なので、**ここで並べ替える**。並べ替えが要ることは
    /// 送り手側の欠陥ではない (受け渡しの形式が決めている)。
    ///
    /// **行も逆順にする。** Syphon の IOSurface は OpenGL の規約で 1 行目が下端なので、
    /// Metal で直に読むと上下が逆に見える (#68)。向きそのものの正しさは
    /// ``SyphonOpenGLOrientationTests`` が OpenGL の受け手で見ている。
    private static func read(_ texture: any MTLTexture) -> (
        width: Int, height: Int, bytes: [UInt8]
    ) {
        let width = texture.width
        let height = texture.height
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        bgra.withUnsafeMutableBytes { destination in
            texture.getBytes(
                destination.baseAddress!, bytesPerRow: width * 4,
                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        var rgba = bgra
        for index in stride(from: 0, to: bgra.count, by: 4) {
            rgba[index] = bgra[index + 2]
            rgba[index + 2] = bgra[index]
        }
        return (width, height, reversingRows(rgba, width: width, height: height))
    }
}

/// GPU を要さない検査。**門の外に置く** — 束の形を見るだけのものまで
/// `RenderDevice.isAvailable` の門の内側に置くと、GPU の無い CI では
/// **振る舞いについて何ひとつ確かめないまま緑になる** ([#1])。
///
/// [#1]: https://github.com/mokume-metal/mokume-syphon/issues/1
@Suite("束の形")
struct SyphonPluginShapeTests {
    @Test("名前をそのまま持つ")
    func plugin_keeps_name() {
        #expect(SyphonPlugin(sending: "mokume test").sendingName == "mokume test")
    }

    @Test("束の写しが増えても、出口は 1 つのまま")
    func copies_share_one_outlet() {
        let plugin = SyphonPlugin(sending: "mokume test")
        let copy = plugin
        // 値型なので写せてしまうが、写しごとにサーバーが立つと受け手の一覧が
        // 同じ名前で埋まる。出口は束を作った時点の 1 つを共有する
        #expect(plugin.sender === copy.sender)
    }
}
