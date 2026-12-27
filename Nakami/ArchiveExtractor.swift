//
//  ArchiveExtractor.swift
//  Nakami
//
//  Created by synchrium on 2026/10/31
//
//  Copyright (C) 2026  synchrium
//

import Foundation
import CArchive
import CZlib

/// 取り出しの結果
nonisolated struct ExtractResult: Sendable {
    var written = 0             // 書き出したファイルの数
    var skipped: [String] = []  // 同じ名前があったので書かなかったもの
    var failed: [String] = []   // 書き出せなかったもの（パスワード付きなど）
    var unwritable = false      // failed の中に、取り出し先に作れなかったものがある（中身は壊れていないかもしれない）
    var damage: String?         // 書庫そのものが壊れているとき、その理由（取り出せたものがあっても、中身は信用できない）
}

/// libarchive で書庫から取り出す
nonisolated enum ArchiveExtractor {
    /// ids の項目を destination の中に取り出す（ids が nil なら全部）。
    /// 書庫の中のパス（フォルダ）はそのまま作る。ただし stripPrefix で始まるパスはそれを取り除く
    /// （「資料/a.txt」だけを「そのまま置く」ときは stripPrefix に「資料/」を渡す）。
    /// 同じ名前のファイルがあれば上書きしない
    static func extract(_ url: URL, ids: Set<Int>?, encoding: NameEncoding, stripPrefix: String = "",
                        passphrase: String? = nil, to destination: URL) throws -> ExtractResult {
        // 取り出し先そのものまでのパスにシンボリックリンクがあると（/tmp → /private/tmp など）、
        // 下の SECURE_SYMLINKS が全部を「危ない」として書かない。取り出し先はユーザーが選んだ場所なので、
        // 先に本当のパスにしておく（書庫の中のリンクを通って外へ書くのは、取り出し先の中では今までどおり防ぐ）
        let destination = realPath(destination)
        let reader = try ArchiveReader.openForRead(url, passphrase: passphrase)
        defer { archive_read_free(reader) }

        // 書き出し側もハンドル。archive_write_disk は「ディスクにファイルを作る」書き出し先
        guard let writer = archive_write_disk_new() else {
            throw ArchiveError.failed(String(localized: "libarchive の初期化に失敗しました"))
        }
        defer { archive_write_free(writer) }
        archive_write_disk_set_options(writer,
            ARCHIVE_EXTRACT_TIME              // 更新日時を書庫のとおりにする
            | ARCHIVE_EXTRACT_NO_OVERWRITE    // 同じ名前のファイルがあれば上書きしない
            | ARCHIVE_EXTRACT_SECURE_SYMLINKS // シンボリックリンクをたどって外に書かない
            | ARCHIVE_EXTRACT_SECURE_NODOTDOT // 「..」を含むパスには書かない
        )

        // 書庫に付いている「ネットから来た」印（quarantine）。取り出したものにも同じ印を付ける
        let quarantine = Quarantine.read(url)
        var created: [URL] = []
        // 印は、途中でエラーになって抜けるときにも必ず付ける（途中で切れた書庫で、先に取り出せたものに
        // 印が付かず、Gatekeeper の確認が働かなかった）。フォルダの日付などは閉じるときにまとめて直されるので、
        // 閉じてから付ける
        defer {
            archive_write_close(writer)
            if let quarantine {
                Quarantine.apply(quarantine, to: created, under: destination)
            }
        }

        var result = ExtractResult()
        var entry: OpaquePointer?
        var index = 0
        while true {
            let r = archive_read_next_header(reader, &entry)
            if r == ARCHIVE_EOF { break }
            if ArchiveReader.isBroken(r) {
                let message = ArchiveReader.errorString(reader)
                // 途中までは取り出せているなら、その分は残して「壊れている」と知らせる
                if created.isEmpty { throw ArchiveError.failed(ArchiveReader.unreadableMessage(reader)) }
                result.damage = message
                break
            }
            guard let entry else { break }
            defer { index += 1 }

            // 一覧のときと同じ順番で読むので、順番（index）が ArchiveEntry.id と一致する
            guard ids?.contains(index) ?? true else {
                archive_read_data_skip(reader)
                continue
            }

            let item = ArchiveReader.makeEntry(entry, id: index)
            let relative = strip(item.safePath(encoding), stripPrefix)
            if relative.isEmpty {
                archive_read_data_skip(reader)
                continue
            }
            let target = destination.appending(path: relative)

            if !item.isDirectory && FileManager.default.fileExists(atPath: target.path) {
                result.skipped.append(relative)
                archive_read_data_skip(reader)
                continue
            }

            // 書き出す先のパスを、表示しているのと同じ文字コードで読んだ名前に差し替える。
            // こうしないと Shift_JIS の名前が化けたままディスクにできてしまう
            archive_entry_copy_pathname(entry, target.path)
            if let link = archive_entry_hardlink(entry) {
                // ハードリンクの元も同じように差し替える（tar で使われる）
                let linkItem = ArchiveEntry(id: -1, rawName: Array(UnsafeRawBufferPointer(start: link, count: strlen(link))),
                                            utf8Name: nil, size: 0, modified: nil, isDirectory: false)
                archive_entry_copy_hardlink(entry, destination.appending(path: strip(linkItem.safePath(encoding), stripPrefix)).path)
            }

            guard archive_write_header(writer, entry) >= ARCHIVE_WARN else {
                result.failed.append(relative)
                result.unwritable = true
                archive_read_data_skip(reader)
                continue
            }
            created.append(target)
            if archive_entry_size(entry) > 0 && !copyData(from: reader, to: writer) {
                result.failed.append(relative)
                // パスワードが違うときなどは、中身の無いファイルが残るので消す
                archive_write_finish_entry(writer)
                try? FileManager.default.removeItem(at: target)
                continue
            } else if !item.isDirectory {
                result.written += 1
            }
            archive_write_finish_entry(writer)
        }
        if result.damage == nil && !gzipIsIntact(url) {
            result.damage = String(localized: "中身が書庫の記録（CRC）と合いません")
        }
        return result
    }

    /// 「ネットから来た」印（拡張属性 com.apple.quarantine。Windows の Zone.Identifier（Mark of the Web）に当たる）。
    /// アーカイブユーティリティと同じく、書庫に印があれば、取り出したもの全部に同じ印を付ける。
    /// こうすると、取り出したアプリを初めて開くときに macOS の確認（Gatekeeper）が働く
    enum Quarantine {
        private static let name = "com.apple.quarantine"

        static func read(_ url: URL) -> [UInt8]? {
            let size = getxattr(url.path, name, nil, 0, 0, 0)
            guard size > 0 else { return nil }
            var value = [UInt8](repeating: 0, count: size)
            guard getxattr(url.path, name, &value, size, 0, 0) == size else { return nil }
            return value
        }

        /// created と、その親のフォルダのうち root より下のもの（書庫にフォルダの項目が無くても作られたもの）に付ける。
        /// root そのもの（ユーザーが選んだ取り出し先）には付けない
        static func apply(_ value: [UInt8], to created: [URL], under root: URL) {
            // 両側を同じように整えてから比べる。standardizedFileURL は「/private/var/…」の「/private」を外すので、
            // 片側だけ整えると、一時フォルダ（Finder へのドラッグ）に取り出したときに一致せず、印が付かなかった
            let rootStd = root.standardizedFileURL.path
            let rootPath = rootStd.hasSuffix("/") ? rootStd : rootStd + "/"
            var paths = Set<String>()
            for url in created {
                var path = url.standardizedFileURL.path
                while path.hasPrefix(rootPath) && path.count > rootPath.count {
                    guard paths.insert(path).inserted else { break }
                    path = (path as NSString).deletingLastPathComponent
                }
            }
            for path in paths {
                // XATTR_NOFOLLOW：シンボリックリンクはリンクそのものに付ける（指す先には付けない）
                _ = setxattr(path, name, value, value.count, 0, XATTR_NOFOLLOW)
            }
        }

        /// 1 つのファイルに付ける（編集して保存した書庫が、元の書庫の印を引き継ぐため）
        static func set(_ value: [UInt8], on url: URL) {
            _ = setxattr(url.path, name, value, value.count, 0, XATTR_NOFOLLOW)
        }
    }

    /// リンクを解いた本当のパス。URL の resolvingSymlinksInPath は「/private/tmp」の「/private」を
    /// わざわざ外して「/tmp」に戻すので、C の realpath を使う
    private static func realPath(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    private static func strip(_ path: String, _ prefix: String) -> String {
        // 取り除くフォルダそのもの（「資料/」に対する「資料」）は空にする（作らない）
        if !prefix.isEmpty && path + "/" == prefix { return "" }
        return prefix.isEmpty || !path.hasPrefix(prefix) ? path : String(path.dropFirst(prefix.count))
    }

    /// gzip（tar.gz など）の中身が、最後に書いてある CRC と合っているか。gzip でなければ true。
    /// libarchive は gzip の CRC を確かめないので（壊れていても成功になる）、zlib で最後まで読んで確かめる
    private static func gzipIsIntact(_ url: URL) -> Bool {
        guard let file = gzopen(url.path, "rb") else { return true }
        defer { gzclose(file) }
        // gzip でないファイルは、そのまま読む（direct）扱いになる
        guard gzdirect(file) == 0 else { return true }
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let n = gzread(file, &buffer, UInt32(buffer.count))
            if n < 0 { return false }
            if n == 0 { break }
        }
        // 途中で切れているときは、読み終わってから Z_BUF_ERROR になる
        var code: Int32 = Z_OK
        _ = gzerror(file, &code)
        return code == Z_OK || code == Z_STREAM_END
    }

    /// 中身を少しずつ読んで書く。失敗したら false（パスワード付きの zip など）。
    /// 7z と AES の zip では、中身が CRC と合わないことが「警告」（ARCHIVE_WARN）で来るので、警告も失敗にする
    private static func copyData(from reader: OpaquePointer, to writer: OpaquePointer) -> Bool {
        var buffer: UnsafeRawPointer?
        var size = 0
        var offset: la_int64_t = 0
        while true {
            let r = archive_read_data_block(reader, &buffer, &size, &offset)
            if r == ARCHIVE_EOF { return true }
            if r < ARCHIVE_OK { return false }
            if let buffer, archive_write_data_block(writer, buffer, size, offset) < Int(ARCHIVE_WARN) {
                return false
            }
        }
    }
}
