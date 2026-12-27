//
//  EditSession.swift
//  Nakami
//
//  Created by synchrium on 2026/11/07
//
//  Copyright (C) 2026  synchrium
//

import Foundation

/// 今ある書庫の編集。書庫を見る窓で全部を一時フォルダに取り出し、新しい書庫の窓に読み込む。
/// 保存するときは書庫を全部書き直す（libarchive には「中の 1 つだけ差し替える」機能が無い。7-Zip も中身は同じやり方）
@MainActor
final class EditSession {
    let id = UUID()
    /// 編集している書庫
    let archiveURL: URL
    /// 取り出した中身を置いた一時フォルダ
    let folder: URL
    let format: ArchiveFormat
    let encoding: WriteEncoding
    /// 元の書庫のパスワード（zip だけ）。保存するときに引き継ぐ
    let password: String?
    /// 元の zip のパスワードの方式。保存するときに引き継ぐ（ZipCrypto の zip を AES にすると、
    /// 送ってきた Windows の人が標準の機能で開けなくなるため）
    let encryption: ZipEncryption?
    /// この窓で一度保存して、元の書庫をもうゴミ箱へ入れたか
    var backedUp = false
    private let accessing: Bool

    init(archiveURL: URL, folder: URL, format: ArchiveFormat, encoding: WriteEncoding, password: String?) {
        self.archiveURL = archiveURL
        self.folder = folder
        self.format = format
        self.encoding = encoding
        self.password = password
        encryption = password == nil ? nil : (Self.zipUsesAES(archiveURL) ? .aes256 : .zipCrypto)
        // 書庫を見る窓を先に閉じても保存できるように、この編集の分の許可も持っておく（数を数える仕組みなので、見る窓の分とは別）
        accessing = archiveURL.startAccessingSecurityScopedResource()
    }

    // MARK: - 窓どうしの受け渡し

    /// 窓を開くときに渡す値（ComposeRequest）は Codable で、URL の許可は運べない。
    /// なので本体はここに置き、窓には id だけを渡す
    private static var sessions: [UUID: EditSession] = [:]

    static func register(_ session: EditSession) {
        sessions[session.id] = session
    }

    static func session(_ id: UUID) -> EditSession? {
        sessions[id]
    }

    /// 編集の窓を閉じたら、許可を返して一時フォルダを消す
    static func close(_ id: UUID) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        if session.accessing { session.archiveURL.stopAccessingSecurityScopedResource() }
        try? FileManager.default.removeItem(at: session.folder)
    }

    // MARK: - 一時フォルダ

    /// 取り出す一時フォルダの親。アプリの起動時に空にする
    nonisolated static var root: URL {
        AppTemp.root.appending(path: "Edit", directoryHint: .isDirectory)
    }

    nonisolated static func newFolder() -> URL {
        root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    }

    // MARK: - 形式

    /// 書き直せる形式か。拡張子で決める（上書きするので、元と同じ形式でしか書かない）
    nonisolated static func format(of url: URL) -> ArchiveFormat? {
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".zip") { return .zip }
        if name.hasSuffix(".7z") { return .sevenZip }
        if name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz") { return .tarGz }
        if name.hasSuffix(".tar.xz") || name.hasSuffix(".txz") { return .tarXz }
        return nil
    }

    /// zip のパスワードが AES か。zip の目次（セントラルディレクトリ）の各項目の圧縮方式が 99 なら AES
    /// （AES の zip は本当の圧縮方式を別の場所に書き、ここには 99 を書く決まり）。
    /// libarchive は方式を教えてくれないので、目次を自分で読む。
    /// 大きな zip でもメモリを使わないように、読むのは末尾と目次だけ。
    /// 目次を読めなかったときは true（弱いほうの ZipCrypto に、黙って変えてしまわないように）
    nonisolated static func zipUsesAES(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return true }
        defer { try? file.close() }
        guard let fileSize = try? file.seekToEnd(), fileSize >= 22 else { return true }
        func read(_ offset: UInt64, _ count: Int) -> [UInt8]? {
            guard offset <= fileSize, UInt64(count) <= fileSize - offset,
                  (try? file.seek(toOffset: offset)) != nil,
                  let data = try? file.read(upToCount: count), data.count == count else { return nil }
            return [UInt8](data)
        }
        func number(_ b: [UInt8], _ i: Int, _ size: Int) -> UInt64 {
            (0..<size).reduce(0) { $0 | UInt64(b[i + $1]) << (8 * UInt64($1)) }
        }

        // 目次の終わりの印（PK\5\6）を後ろから探す（後ろにコメントが付いていることがある）
        let tailSize = Int(min(fileSize, 22 + 0xFFFF))
        let tailStart = fileSize - UInt64(tailSize)
        guard let tail = read(tailStart, tailSize),
              let end = stride(from: tailSize - 22, through: 0, by: -1).first(where: { number(tail, $0, 4) == 0x0605_4B50 })
        else { return true }
        var directorySize = number(tail, end + 12, 4)
        var directoryStart = number(tail, end + 16, 4)
        var directoryEnd = tailStart + UInt64(end)

        // 4 GB を超える zip や項目の多い zip（ZIP64）では、本当の値は別の場所（PK\6\6）にある。
        // その場所は、終わりの印のすぐ前（PK\6\7）に書いてある
        if directoryEnd >= 20, let locator = read(directoryEnd - 20, 20), number(locator, 0, 4) == 0x0706_4B50,
           let end64 = read(number(locator, 8, 8), 56), number(end64, 0, 4) == 0x0606_4B50 {
            directorySize = number(end64, 40, 8)
            directoryStart = number(end64, 48, 8)
            directoryEnd = number(locator, 8, 8)
        }

        // 前に別のもの（自己展開のプログラムなど）が付いた zip は、書いてある場所がずれているので、終わりから数える
        guard directorySize <= directoryEnd, directorySize <= 1 << 30 else { return true }
        if directoryStart + directorySize != directoryEnd { directoryStart = directoryEnd - directorySize }
        guard let directory = read(directoryStart, Int(directorySize)) else { return true }

        // 目次の先頭から、各項目（PK\1\2）を順に見る
        var p = 0
        while p + 46 <= directory.count {
            guard number(directory, p, 4) == 0x0201_4B50 else { return true }
            let encrypted = number(directory, p + 8, 2) & 1 != 0
            if encrypted && number(directory, p + 10, 2) == 99 { return true }
            p += 46 + Int(number(directory, p + 28, 2) + number(directory, p + 30, 2) + number(directory, p + 32, 2))
        }
        return false
    }

    // MARK: - 上書き保存

    /// 新しい書庫（一時ファイル）で元の書庫を置き換える。
    /// その窓で最初の保存なら、元の書庫はゴミ箱へ入れる（失敗しても「戻す」で戻せるように）。
    /// 2 回目からは前に保存したものをそのまま置き換える。
    /// 先に同じフォルダへ別の名前で全部コピーし終えてから、名前を付け替えて入れ替える。
    /// 途中で失敗しても（空き容量が足りないなど）、前の書庫はそのまま残る
    func replace(with newFile: URL) throws {
        let fm = FileManager.default
        let staged = archiveURL.deletingLastPathComponent().appending(path: ".Nakami-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: staged) }   // うまくいけば、もう無い
        do {
            try fm.copyItem(at: newFile, to: staged)
        } catch {
            throw ArchiveError.failed(String(localized: "保存できませんでした（元の書庫はそのままです）: \(error.localizedDescription)"))
        }
        // 元の書庫に「ネットから来た」印（quarantine）があれば引き継ぐ。
        // 無くすと、中のアプリを取り出して開くときに macOS の確認（Gatekeeper）が働かなくなる
        if let quarantine = ArchiveExtractor.Quarantine.read(archiveURL) {
            ArchiveExtractor.Quarantine.set(quarantine, on: staged)
        }

        var trashed: NSURL?
        if !backedUp {
            do {
                // ゴミ箱へ（Windows の SHFileOperation に FOF_ALLOWUNDO を付けたものに当たる）
                try fm.trashItem(at: archiveURL, resultingItemURL: &trashed)
            } catch {
                throw ArchiveError.failed(String(localized: "元の書庫をゴミ箱に入れられませんでした: \(error.localizedDescription)"))
            }
        }
        // rename は、同じ名前があれば一度に入れ替える（Windows の MoveFileEx に MOVEFILE_REPLACE_EXISTING を付けたものに当たる）
        guard rename(staged.path, archiveURL.path) == 0 else {
            let reason = String(cString: strerror(errno))
            if let trashed = trashed as URL? {
                // 置けなかったら、ゴミ箱から元に戻す
                try? fm.moveItem(at: trashed, to: archiveURL)
                throw ArchiveError.failed(String(localized: "保存できませんでした（元の書庫は戻しました）: \(reason)"))
            }
            throw ArchiveError.failed(String(localized: "保存できませんでした（元の書庫はそのままです）: \(reason)"))
        }
        backedUp = true
    }
}

extension Notification.Name {
    /// 書庫を上書き保存した。object は書庫の URL。同じ書庫を開いている見る窓が読み直す
    static let archiveDidChange = Notification.Name("NakamiArchiveDidChange")
}
