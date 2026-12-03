import Foundation
import AppKit
import Combine
import UniformTypeIdentifiers

@MainActor
class PackageStore: ObservableObject {
    @Published var packages: [UnityPackage] = []
    @Published var settings: AppSettings = .default
    @Published var errorMessage: String?
    @Published var successMessage: String?
    @Published var needsOutputDirectorySetup: Bool = false
    @Published var missingPackages: [UUID] = []
    @Published var integrityIssues: [IntegrityIssue] = []
    @Published var showIntegrityDialog: Bool = false

    private let packagesURL: URL
    private let settingsURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("UnityPackageManager")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        packagesURL = dir.appendingPathComponent("packages.json")
        settingsURL = dir.appendingPathComponent("settings.json")
        load()
    }

    // MARK: - Persistence

    func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: packagesURL),
           let loaded = try? decoder.decode([UnityPackage].self, from: data) {
            packages = loaded
        }
        if let data = try? Data(contentsOf: settingsURL),
           let loaded = try? decoder.decode(AppSettings.self, from: data) {
            settings = loaded
        }
        normalizeStoredPaths()
        if !settings.hasLaunched || settings.outputDirectory.isEmpty {
            needsOutputDirectorySetup = true
        }
        checkMissingFiles()
    }

    /// 旧データのパス表記を「整理先パス」に統一する（#5）。
    /// additionalPaths にソースパスが保存されている旧データや、改名を経て
    /// 整理先パスになっているデータが混在しているため、ファイル名から
    /// 期待される整理先パスへ寄せる。変更があった場合は元の packages.json を
    /// packages.json.bak として1世代だけ残してから保存する。
    private func normalizeStoredPaths() {
        guard !settings.outputDirectory.isEmpty else { return }
        var changed = false
        for i in packages.indices {
            guard let dir = packageDirectory(packages[i]) else { continue }
            if !packages[i].filePath.isEmpty {
                let expected = dir.appendingPathComponent(URL(fileURLWithPath: packages[i].filePath).lastPathComponent).path
                if expected != packages[i].filePath {
                    packages[i].filePath = expected
                    changed = true
                }
            }
            let mapped = packages[i].additionalPaths.map {
                dir.appendingPathComponent(URL(fileURLWithPath: $0).lastPathComponent).path
            }
            if mapped != packages[i].additionalPaths {
                packages[i].additionalPaths = mapped
                changed = true
            }
        }
        if changed {
            let fm = FileManager.default
            let bakURL = packagesURL.appendingPathExtension("bak")
            if !fm.fileExists(atPath: bakURL.path) {
                try? fm.copyItem(at: packagesURL, to: bakURL)
            }
            save()
        }
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        if let data = try? encoder.encode(packages) { try? data.write(to: packagesURL) }
        if let data = try? encoder.encode(settings) { try? data.write(to: settingsURL) }
    }

    // MARK: - First Launch Setup

    func runFirstLaunchSetup() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "ここを使う"
        panel.message = "unitypackageファイルの整理先フォルダを選択してください"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if panel.runModal() == .OK, let url = panel.url {
            settings.outputDirectory = url.path
        } else {
            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
            settings.outputDirectory = downloads.appendingPathComponent("UnityPackages").path
        }
        settings.hasLaunched = true
        needsOutputDirectorySetup = false
        save()
    }

    // MARK: - CRUD

    func add(_ package: UnityPackage) {
        // 前提チェック
        if settings.outputDirectory.isEmpty {
            showError("整理先フォルダが未設定です。設定から保存先を選んでください。")
            return
        }
        if package.filePath.isEmpty {
            // メインファイル未選択の場合でも、追加ファイルのみで登録したいケースはあるが
            // ここでは明示的にエラーを出して分かりやすくする
            // もし許容したい場合はこのチェックを外してください
            showError("ファイルが選択されていません")
            return
        }

        var pkg = package
        if !pkg.filePath.isEmpty {
            if let copied = copyToDestination(pkg) {
                pkg.filePath = copied.mainPath
                pkg.fileName = URL(fileURLWithPath: copied.mainPath).lastPathComponent
                // #5: 追加ファイルも整理先パスで保存する（ソースパスは残さない）
                pkg.additionalPaths = copied.additionalPaths
            } else {
                showError("「\(pkg.name)」のファイルコピーに失敗しました。選択したファイルの存在と、整理先フォルダの設定を確認してください。")
                return
            }
        }
        packages.append(pkg)
        save()
        showSuccess("「\(pkg.name)」を追加しました")
    }

    func update(_ package: UnityPackage) {
        guard let idx = packages.firstIndex(where: { $0.id == package.id }) else { return }
        let old = packages[idx]
        var pkg = package
        let fm = FileManager.default

        guard let oldDir = packageDirectory(old), let newDir = packageDirectory(pkg) else {
            // 整理先未設定時はメタデータだけ保存する
            packages[idx] = pkg
            save()
            return
        }

        let reorganizing = oldDir != newDir
        var movedDirectory = false

        do {
            // ① フォルダ名・パッケージ名が変わった場合はフォルダごと移動する。
            //    1ファイルずつコピーして旧フォルダを消す方式だと、途中失敗で
            //    実体を失う恐れがあるため moveItem に寄せる（旧 #3 の対策）。
            if reorganizing {
                if fm.fileExists(atPath: oldDir.path) {
                    if fm.fileExists(atPath: newDir.path) {
                        throw NSError(domain: "PackageStore", code: 1, userInfo: [
                            NSLocalizedDescriptionKey: "移動先フォルダが既に存在します: \(newDir.lastPathComponent)"
                        ])
                    }
                    try fm.createDirectory(at: newDir.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: oldDir, to: newDir)
                    movedDirectory = true
                } else {
                    try fm.createDirectory(at: newDir, withIntermediateDirectories: true)
                }
            } else {
                try fm.createDirectory(at: newDir, withIntermediateDirectories: true)
            }

            // ② メインファイル
            //    編集で差し替えられた場合（旧整理先パスと異なる外部ファイルが
            //    選ばれた場合）は、名前・フォルダ不変でもコピーする（旧 #2 の対策）。
            let oldMainName = old.filePath.isEmpty ? "" : URL(fileURLWithPath: old.filePath).lastPathComponent
            if !pkg.filePath.isEmpty {
                let picked = URL(fileURLWithPath: pkg.filePath)
                let destMain = newDir.appendingPathComponent(picked.lastPathComponent)
                if pkg.filePath == old.filePath || picked.path == destMain.path {
                    // 差し替えなし: 置き場所だけ新しいフォルダに追従
                    if !oldMainName.isEmpty {
                        pkg.filePath = newDir.appendingPathComponent(oldMainName).path
                        pkg.fileName = oldMainName
                    }
                } else if fm.fileExists(atPath: picked.path) {
                    if fm.fileExists(atPath: destMain.path) { try fm.removeItem(at: destMain) }
                    try fm.copyItem(at: picked, to: destMain)
                    // ファイル名が変わった場合は前のメインコピーを残さない
                    if !oldMainName.isEmpty && oldMainName != picked.lastPathComponent {
                        let prev = newDir.appendingPathComponent(oldMainName)
                        if fm.fileExists(atPath: prev.path) { try? fm.removeItem(at: prev) }
                    }
                    pkg.filePath = destMain.path
                    pkg.fileName = picked.lastPathComponent
                } else {
                    // 選ばれたパスに実体がない場合は旧ファイルの場所を維持
                    if !oldMainName.isEmpty {
                        pkg.filePath = newDir.appendingPathComponent(oldMainName).path
                        pkg.fileName = oldMainName
                    }
                }
            }

            // ③ 追加ファイル・フォルダ（#12 の対策）
            //    additionalPaths は整理先パスで統一する。フォームから来た各要素は
            //    (a) 登録済みの整理先パス（そのまま／旧フォルダなら付け替え）
            //    (b) 今回新たに選ばれた外部のソースパス（コピーして整理先パス化）
            //    のどちらかとして扱う。再編成の有無にかかわらず必ず実体を伴わせる。
            let oldNames = old.additionalPaths.map { URL(fileURLWithPath: $0).lastPathComponent }
            var finalAdditional: [String] = []
            for entry in pkg.additionalPaths where !entry.isEmpty {
                let itemName = URL(fileURLWithPath: entry).lastPathComponent
                guard !itemName.isEmpty else { continue }
                let dest = newDir.appendingPathComponent(itemName)
                if entry == dest.path || entry == oldDir.appendingPathComponent(itemName).path {
                    finalAdditional.append(dest.path)
                } else if fm.fileExists(atPath: entry) {
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                    try fm.copyItem(at: URL(fileURLWithPath: entry), to: dest)
                    finalAdditional.append(dest.path)
                } else {
                    // 実体が見つからない要素も整理先パスに寄せて記録し、
                    // 整合性チェックで欠損として検出できるようにする
                    finalAdditional.append(dest.path)
                }
            }
            var seen = Set<String>()
            finalAdditional = finalAdditional.filter { seen.insert($0).inserted }

            // ④ 編集でリストから外された追加ファイルは、整理先のコピーも消す
            //    （2026-12-03 決定）。安全のため、消すのは新しいパッケージ
            //    フォルダ配下の実体だけに限定する。
            let finalNames = Set(finalAdditional.map { URL(fileURLWithPath: $0).lastPathComponent })
            for itemName in oldNames where !itemName.isEmpty && !finalNames.contains(itemName) {
                let target = newDir.appendingPathComponent(itemName)
                if target.path.hasPrefix(newDir.path + "/"), fm.fileExists(atPath: target.path) {
                    try? fm.removeItem(at: target)
                }
            }
            pkg.additionalPaths = finalAdditional
        } catch {
            // 失敗時はフォルダ移動を巻き戻し、登録内容は変更しない
            if movedDirectory, fm.fileExists(atPath: newDir.path), !fm.fileExists(atPath: oldDir.path) {
                try? fm.moveItem(at: newDir, to: oldDir)
            }
            showError("「\(pkg.name)」の更新に失敗しました: \(error.localizedDescription)")
            return
        }

        packages[idx] = pkg
        save()
        NotificationCenter.default.post(name: .packageUpdated, object: pkg.folder)
        showSuccess("「\(pkg.name)」を更新しました")
    }

    func deleteFromList(_ package: UnityPackage) {
        packages.removeAll { $0.id == package.id }
        save()
        showSuccess("「\(package.name)」をリストから削除しました")
    }

    func deleteWithFile(_ package: UnityPackage) {
        if let pkgDir = packageDirectory(package) {
            let fm = FileManager.default
            if fm.fileExists(atPath: pkgDir.path) {
                do {
                    try fm.removeItem(at: pkgDir)
                } catch {
                    showError("フォルダの削除に失敗: \(error.localizedDescription)")
                    return
                }
            }
        }
        packages.removeAll { $0.id == package.id }
        save()
        showSuccess("「\(package.name)」をフォルダごと削除しました")
    }

    // MARK: - Reset

    func resetPackages() {
        packages = []
        missingPackages = []
        save()
        showSuccess("パッケージ一覧をリセットしました")
    }

    func resetAll() {
        packages = []
        settings = .default
        needsOutputDirectorySetup = true
        save()
        showSuccess("すべての設定をリセットしました")
    }

    /// 整理先フォルダを変更する。moveFiles=true の場合は既存ファイルも移動する
    func changeOutputDirectory(to newPath: String, moveFiles: Bool) {
        let fm = FileManager.default
        let oldPath = settings.outputDirectory
        guard !oldPath.isEmpty, oldPath != newPath else {
            settings.outputDirectory = newPath
            save()
            return
        }

        let oldRoot = URL(fileURLWithPath: oldPath)
        let newRoot = URL(fileURLWithPath: newPath)

        // moveFiles=false の場合はパスだけ変更して終了
        guard moveFiles else {
            settings.outputDirectory = newPath
            save()
            showSuccess("整理先フォルダを変更しました")
            return
        }

        // 既存ファイルを移動
        var movedCount = 0
        var failedCount = 0
        for i in 0..<packages.count {
            let pkg = packages[i]
            guard !pkg.filePath.isEmpty else { continue }

            // 旧ディレクトリ・新ディレクトリ
            let oldDir = oldRoot.appendingPathComponent(pkg.folder).appendingPathComponent(pkg.name)
            let newDir = newRoot.appendingPathComponent(pkg.folder).appendingPathComponent(pkg.name)

            guard fm.fileExists(atPath: oldDir.path) else { continue }

            do {
                try fm.createDirectory(at: newDir.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: newDir.path) { try fm.removeItem(at: newDir) }
                try fm.moveItem(at: oldDir, to: newDir)

                // filePath を新しいパスに更新
                let fileName = URL(fileURLWithPath: pkg.filePath).lastPathComponent
                packages[i].filePath = newDir.appendingPathComponent(fileName).path

                // additionalPaths も新しい整理先に合わせて更新
                packages[i].additionalPaths = packages[i].additionalPaths.map { addPath in
                    let itemName = URL(fileURLWithPath: addPath).lastPathComponent
                    return newDir.appendingPathComponent(itemName).path
                }

                movedCount += 1
            } catch {
                failedCount += 1
            }
        }

        settings.outputDirectory = newPath
        save()

        if failedCount > 0 {
            showError("\(failedCount)件の移動に失敗しました（\(movedCount)件成功）")
        } else if movedCount > 0 {
            showSuccess("\(movedCount)件のパッケージを移動しました")
        } else {
            showSuccess("整理先フォルダを変更しました")
        }
    }

    func addFolder(_ name: String) {
        guard !settings.folders.contains(name) else { return }
        settings.folders.append(name)
        save()
    }

    /// フォルダを削除し、内包パッケージをリスト・ファイルごと削除する
    func deleteFolderWithPackages(_ name: String) {
        let fm = FileManager.default
        // 該当カテゴリのパッケージを全て削除
        let targets = packages.filter { $0.folder == name }
        for pkg in targets {
            if let pkgDir = packageDirectory(pkg), fm.fileExists(atPath: pkgDir.path) {
                try? fm.removeItem(at: pkgDir)
            }
        }
        // カテゴリフォルダ自体も削除（空なら）
        if !settings.outputDirectory.isEmpty {
            let categoryDir = URL(fileURLWithPath: settings.outputDirectory).appendingPathComponent(name)
            if fm.fileExists(atPath: categoryDir.path) {
                try? fm.removeItem(at: categoryDir)
            }
        }
        packages.removeAll { $0.folder == name }
        settings.folders.removeAll { $0 == name }
        save()
        showSuccess("「\(name)」と\(targets.count)件のパッケージを削除しました")
    }

    /// フォルダを削除し、内包パッケージを「未分類」へ移動する
    func deleteFolderKeepPackages(_ name: String) {
        let uncategorized = "未分類"
        // 「未分類」フォルダがなければ追加
        if !settings.folders.contains(uncategorized) {
            settings.folders.append(uncategorized)
        }
        // 該当カテゴリのパッケージを「未分類」へ移動（ファイルも移動）
        let targets = packages.indices.filter { packages[$0].folder == name }
        var failedNames: [String] = []
        for i in targets {
            let old = packages[i]
            var pkg = old
            pkg.folder = uncategorized
            let fm = FileManager.default
            guard let oldDir = packageDirectory(old), let newDir = packageDirectory(pkg) else { continue }

            if fm.fileExists(atPath: oldDir.path) {
                do {
                    try fm.createDirectory(at: newDir.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: newDir.path) {
                        throw NSError(domain: "PackageStore", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: "移動先フォルダが既に存在します: \(newDir.lastPathComponent)"
                        ])
                    }
                    try fm.moveItem(at: oldDir, to: newDir)
                } catch {
                    // 移動に失敗したパッケージはパスも含めて一切変更しない
                    // （実体がない場所を指すパスを保存しない。旧 #4 の対策）
                    failedNames.append(old.name)
                    continue
                }
            }
            // filePath と additionalPaths の両方を新しい整理先へ付け替える
            if !old.filePath.isEmpty {
                pkg.filePath = newDir.appendingPathComponent(URL(fileURLWithPath: old.filePath).lastPathComponent).path
            }
            pkg.additionalPaths = old.additionalPaths.map {
                newDir.appendingPathComponent(URL(fileURLWithPath: $0).lastPathComponent).path
            }
            packages[i] = pkg
        }
        settings.folders.removeAll { $0 == name }
        save()
        if failedNames.isEmpty {
            showSuccess("「\(name)」を削除し、\(targets.count)件を未分類へ移動しました")
        } else {
            showError("「\(failedNames.joined(separator: "、"))」の移動に失敗したため、そのパッケージは変更していません")
        }
    }

    // MARK: - File Organization

    /// 整理先/カテゴリ/パッケージ名/ ディレクトリを返す
    func packageDirectory(_ package: UnityPackage) -> URL? {
        guard !settings.outputDirectory.isEmpty else { return nil }
        return URL(fileURLWithPath: settings.outputDirectory)
            .appendingPathComponent(package.folder)
            .appendingPathComponent(package.name)
    }

    /// ファイルを 整理先/カテゴリ/パッケージ名/ へコピーして新パスを返す（新規追加用）
    /// 戻り値はメインファイルの整理先パスと、コピーできた追加ファイルの整理先パス一覧
    private func copyToDestination(_ package: UnityPackage) -> (mainPath: String, additionalPaths: [String])? {
        let fm = FileManager.default
        let src = URL(fileURLWithPath: package.filePath)
        guard fm.fileExists(atPath: src.path), !settings.outputDirectory.isEmpty else { return nil }

        let destDir = URL(fileURLWithPath: settings.outputDirectory)
            .appendingPathComponent(package.folder)
            .appendingPathComponent(package.name)
        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        } catch {
            showError("フォルダの作成に失敗: \(error.localizedDescription)")
            return nil
        }

        // メインファイルをコピー
        let dest = destDir.appendingPathComponent(src.lastPathComponent)
        if src.path != dest.path {
            do {
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: src, to: dest)
            } catch {
                showError("ファイルのコピーに失敗: \(error.localizedDescription)")
                return nil
            }
        }

        // 追加ファイル・フォルダをコピー（コピーできたものだけ整理先パスを返す）
        var copiedAdditional: [String] = []
        for addPath in package.additionalPaths {
            let addSrc = URL(fileURLWithPath: addPath)
            guard fm.fileExists(atPath: addSrc.path) else { continue }
            let addDest = destDir.appendingPathComponent(addSrc.lastPathComponent)
            if addSrc.path == addDest.path {
                copiedAdditional.append(addDest.path)
                continue
            }
            do {
                if fm.fileExists(atPath: addDest.path) { try fm.removeItem(at: addDest) }
                try fm.copyItem(at: addSrc, to: addDest)
                copiedAdditional.append(addDest.path)
            } catch {
                showError("追加ファイルのコピーに失敗: \(addSrc.lastPathComponent)")
            }
        }

        return (mainPath: dest.path, additionalPaths: copiedAdditional)
    }

    func revealInFinder(_ package: UnityPackage) {
        guard !package.filePath.isEmpty else { return }
        NSWorkspace.shared.selectFile(package.filePath, inFileViewerRootedAtPath: "")
    }

    func openOutputDirectory() {
        guard !settings.outputDirectory.isEmpty else { return }
        let url = URL(fileURLWithPath: settings.outputDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    // エクスポートとインポート機能はもう少し仕様の詰めが必要なのでオミット
    // func exportCSV() { ... }
    // func importCSV() { ... }

    // MARK: - Integrity Check

    func checkMissingFiles() {
        let fm = FileManager.default
        var issues: [IntegrityIssue] = []
        var missingIDs: [UUID] = []

        for pkg in packages {
            // メインファイルのチェック
            if !pkg.filePath.isEmpty && !fm.fileExists(atPath: pkg.filePath) {
                if !missingIDs.contains(pkg.id) { missingIDs.append(pkg.id) }
                issues.append(IntegrityIssue(kind: .missingFile, packageName: pkg.name, path: pkg.filePath))
            }
            // 追加ファイル・フォルダのチェック（#5 以降は整理先パスそのものを見る）
            for addPath in pkg.additionalPaths {
                if !fm.fileExists(atPath: addPath) {
                    if !missingIDs.contains(pkg.id) { missingIDs.append(pkg.id) }
                    let itemName = URL(fileURLWithPath: addPath).lastPathComponent
                    issues.append(IntegrityIssue(kind: .missingFile, packageName: "\(pkg.name)（追加: \(itemName)）", path: addPath))
                }
            }
        }
        missingPackages = missingIDs

        // 整理先にある未登録の .unitypackage
        if !settings.outputDirectory.isEmpty {
            var registeredPaths = Set(packages.map { $0.filePath })
            for pkg in packages {
                for addPath in pkg.additionalPaths {
                    registeredPaths.insert(addPath)
                }
            }
            let outputURL = URL(fileURLWithPath: settings.outputDirectory)
            if let enumerator = fm.enumerator(at: outputURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                for case let fileURL as URL in enumerator {
                    guard fileURL.pathExtension.lowercased() == "unitypackage" else { continue }
                    if !registeredPaths.contains(fileURL.path) {
                        issues.append(IntegrityIssue(kind: .unregistered, packageName: fileURL.deletingPathExtension().lastPathComponent, path: fileURL.path))
                    }
                }
            }
        }

        integrityIssues = issues
        if !issues.isEmpty { showIntegrityDialog = true }
    }

    func isMissing(_ package: UnityPackage) -> Bool {
        missingPackages.contains(package.id)
    }

    // MARK: - Helpers

    var allFolders: [String] {
        let used = Set(packages.map { $0.folder })
        let extra = used.filter { !settings.folders.contains($0) }
        return settings.folders + extra.sorted()
    }

    private func showError(_ msg: String) {
        errorMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.errorMessage = nil }
    }

    private func showSuccess(_ msg: String) {
        successMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { self.successMessage = nil }
    }
}
