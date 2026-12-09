//
//  TypoConverter.swift
//  LangSwitcher
//
//  Copyright (C) 2026 peepboy
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program.  If not, see <https://www.gnu.org/licenses/>.
//

import AppKit

@MainActor
class TypoConverter {
    static let shared = TypoConverter()

    private static let clipboardRestoreDelay: TimeInterval = 0.15
    private static let clipboardTimeout: TimeInterval = 2.0

    private let eventSource: CGEventSource? = CGEventSource(stateID: .combinedSessionState)
    private var isConvertingInProgress = false
    private var savedClipboardString: String?

    private var correctionGeneration: Int = 0

    private var correctionTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    private init() {}

    // MARK: - Smart Auto Typo Detection Engine
    func detectAndConvert(englishInput: String) -> String? {
        // 🛡️ [수복 포인트 1] 특수문자(' ") 및 대소문자 정제 후 예외 단어 검사
        let cleanedInput = englishInput
            .lowercased()
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))

        if TypoExceptionManager.shared.isExcluded(cleanedInput) || TypoExceptionManager.shared.isExcluded(englishInput) {
            dprint("🛡️ [TypoConverter] 예외 단어 감지됨 (\(englishInput)). 스마트 오타 교정을 스킵합니다.")
            return nil
        }

        guard englishInput.count >= 2 else { return nil }

        let containsEnglish = englishInput.contains { $0.isASCII && $0.isLetter }
        guard containsEnglish else { return nil }

        let converted = convertToKo(englishInput)
        var hasSyllable = false
        var hasIncomplete = false

        for char in converted {
            guard let scalar = char.unicodeScalars.first else { continue }
            if scalar.value >= 0xAC00 && scalar.value <= 0xD7A3 { hasSyllable = true }
            else if (scalar.value >= 0x3130 && scalar.value <= 0x318F) || (char.isASCII && char.isLetter) { hasIncomplete = true }
        }

        if hasSyllable {
            if !hasIncomplete { return converted }
            else {
                let containsKoreanSyllable = englishInput.unicodeScalars.contains { $0.value >= 0xAC00 && $0.value <= 0xD7A3 }
                if containsEnglish && containsKoreanSyllable {
                    let cleaned = String(converted.filter { char in
                        guard let val = char.unicodeScalars.first?.value else { return true }
                        return !(val >= 0x3130 && val <= 0x318F) && !(char.isASCII && char.isLetter)
                    })
                    if !cleaned.isEmpty { return cleaned }
                }
            }
        }
        return nil
    }

    // MARK: - Manual Shortcut Typo Correction
    func executeCorrection() {
        let currentBuffer = EventMonitor.shared.typingBuffer
        let cleanedBuffer = currentBuffer
            .lowercased()
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))

        // 🛡️ 1. [방어 로직] 오타 교정 예외 단어 검증
        if TypoExceptionManager.shared.isExcluded(cleanedBuffer) || TypoExceptionManager.shared.isExcluded(currentBuffer) {
            dprint("🛡️ [TypoConverter] 예외 단어 감지됨 (\(currentBuffer)). 스마트 오타 교정을 스킵합니다.")
            return
        }

        guard !isConvertingInProgress else { return }
        isConvertingInProgress = true

        if currentBuffer.count >= 10 {
            HUDManager.shared.showHUD(languageName: String(localized: "⏳ Correcting..."))
        }

        correctionGeneration &+= 1
        let myGeneration = correctionGeneration

        timeoutTask?.cancel()
        timeoutTask = nil
        correctionTask?.cancel()
        correctionTask = nil

        self.backupClipboard()
        let initialCount = NSPasteboard.general.changeCount

        correctionTask = Task { [weak self] in
            guard let self = self else { return }

            let calculatedTimeout = Self.clipboardTimeout

            let myTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(calculatedTimeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.forceCancelAndCleanup()
            }

            defer { myTimeoutTask.cancel() }
            var wasCancelled = false

            do {
                let localPB = NSPasteboard.general
                var selectedText = ""
                var didFallback = false
                var currentChangeCount = initialCount

                if !currentBuffer.isEmpty {
                    let length = currentBuffer.count
                    for _ in 0..<length {
                        self.postKeyEvent(keyCode: 123, modifiers: .maskShift)
                        try await Task.sleep(nanoseconds: 2_000_000)
                    }

                    self.postKeyEvent(keyCode: 8, modifiers: .maskCommand)

                    for _ in 0..<30 {
                        try await Task.sleep(nanoseconds: 10_000_000)
                        if localPB.changeCount != currentChangeCount { break }
                    }

                    if localPB.changeCount != currentChangeCount, let text = localPB.string(forType: .string), !text.isEmpty {
                        selectedText = text
                        currentChangeCount = localPB.changeCount
                    } else {
                        didFallback = true
                    }
                } else {
                    self.postKeyEvent(keyCode: 8, modifiers: .maskCommand)
                    for _ in 0..<30 {
                        try await Task.sleep(nanoseconds: 10_000_000)
                        if localPB.changeCount != currentChangeCount { break }
                    }

                    if localPB.changeCount != currentChangeCount, let text = localPB.string(forType: .string), !text.isEmpty {
                        if text.hasSuffix("\n") || text.hasSuffix("\r\n") { didFallback = true }
                        else {
                            selectedText = text
                            currentChangeCount = localPB.changeCount
                        }
                    } else { didFallback = true }
                }

                if didFallback && selectedText.isEmpty {
                    self.postKeyEvent(keyCode: 124, modifiers: [])
                    try await Task.sleep(nanoseconds: 10_000_000)

                    self.postKeyEvent(keyCode: 123, modifiers: [.maskAlternate, .maskShift])
                    try await Task.sleep(nanoseconds: 20_000_000)

                    self.postKeyEvent(keyCode: 8, modifiers: .maskCommand)

                    for _ in 0..<30 {
                        try await Task.sleep(nanoseconds: 10_000_000)
                        if localPB.changeCount != currentChangeCount { break }
                    }

                    if localPB.changeCount != currentChangeCount, let text = localPB.string(forType: .string), !text.isEmpty {
                        selectedText = text
                    }
                }

                if !selectedText.isEmpty {
                    let convertedText = self.convertString(selectedText)
                    localPB.clearContents()
                    localPB.setString(convertedText, forType: .string)

                    try await Task.sleep(nanoseconds: 20_000_000)
                    self.postKeyEvent(keyCode: 9, modifiers: .maskCommand)

                    try await Task.sleep(nanoseconds: UInt64(Self.clipboardRestoreDelay * 1_000_000_000))

                    EventMonitor.shared.clearTypingBuffer()
                    for char in convertedText { EventMonitor.shared.appendToTypingBuffer(char) }
                } else {
                    self.postKeyEvent(keyCode: 124, modifiers: [])
                }
            } catch {
                wasCancelled = true
            }

            if self.correctionGeneration == myGeneration {
                if Task.isCancelled || wasCancelled { self.forceCancelAndCleanup() }
                else { await self.cleanupAfterSuccess() }
            } else {
                self.isConvertingInProgress = false
            }
        }
    }

    private func cleanupAfterSuccess() async {
        self.timeoutTask?.cancel()
        self.timeoutTask = nil
        self.correctionTask = nil

        await self.restoreClipboard()
        self.isConvertingInProgress = false
    }

    func forceCancelAndCleanup() {
        self.timeoutTask?.cancel()
        self.timeoutTask = nil

        self.correctionTask?.cancel()
        self.correctionTask = nil

        self.isInProgressCleanup()
    }

    private func isInProgressCleanup() {
        self.isConvertingInProgress = false
        Task { @MainActor in
            await TypoConverter.shared.restoreClipboard()
        }
    }

    private func backupClipboard() {
        self.savedClipboardString = NSPasteboard.general.string(forType: .string)
    }

    private func restoreClipboard() async {
        guard let saved = savedClipboardString else { return }
        let pb = NSPasteboard.general
        let injectedCount = pb.changeCount

        try? await Task.sleep(for: .milliseconds(150))

        guard pb.changeCount == injectedCount else {
            dprint("⚠️ [TypoConverter] 붙여넣기 대기 중 클립보드 외부 변조 감지. 유저 데이터를 보호하기 위해 원상 복구를 중단합니다.")
            self.savedClipboardString = nil
            return
        }

        pb.clearContents()
        pb.setString(saved, forType: .string)
        self.savedClipboardString = nil
    }

    private func postKeyEvent(keyCode: CGKeyCode, modifiers: CGEventFlags) {
        simulateKey(keyCode: keyCode, modifiers: modifiers)
    }

    private func simulateKey(keyCode: CGKeyCode, modifiers: CGEventFlags) {
        guard let src = eventSource else { return }
        let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true)
        down?.flags = modifiers
        down?.post(tap: .cghidEventTap)

        let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
        up?.flags = modifiers
        up?.post(tap: .cghidEventTap)
    }

    private func convertString(_ text: String) -> String {
        let containsEnglish = text.contains { $0.isASCII && $0.isLetter }
        let containsKoreanSyllable = text.unicodeScalars.contains { $0.value >= 0xAC00 && $0.value <= 0xD7A3 }

        if containsEnglish && containsKoreanSyllable {
            let converted = convertToKo(text)
            let cleaned = String(converted.filter { char in
                guard let val = char.unicodeScalars.first?.value else { return true }
                return !(val >= 0x3130 && val <= 0x318F) && !(char.isASCII && char.isLetter)
            })
            if !cleaned.isEmpty { return cleaned }
        }

        let hasKorean = text.unicodeScalars.contains {
            ($0.value >= 0xAC00 && $0.value <= 0xD7A3) || ($0.value >= 0x3130 && $0.value <= 0x318F)
        }
        return hasKorean ? convertToEn(text) : convertToKo(text)
    }

    // MARK: - 2-Bulsik Hangul Automata Engine
    func convertToKo(_ englishText: String) -> String {
        let chos = Array("ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ")
        let jungs = Array("ㅏㅐㅑㅒㅓㅔㅕㅖㅗㅘㅙㅚㅛㅜㅝㅞㅟㅠㅡㅢㅣ")
        let jongs = Array(" ㄱㄲㄳㄴㄵㄶㄷㄹㄺㄻㄼㄽㄾㄿㅀㅁㅂㅄㅅㅆㅇㅈㅊㅋㅌㅍㅎ")
        let doubleJongs: [String: String] = ["ㄱㅅ":"ㄳ", "ㄴㅈ":"ㄵ", "ㄴㅎ":"ㄶ", "ㄹㄱ":"ㄺ", "ㄹㅁ":"ㄻ", "ㄹㅂ":"ㄼ", "ㄹㅅ":"ㄽ", "ㄹㅌ":"ㄾ", "ㄹㅍ":"ㄿ", "ㄹㅎ":"ㅀ", "ㅂㅅ":"ㅄ"]
        let doubleJungs: [String: String] = ["ㅗㅏ":"ㅘ", "ㅗㅐ":"ㅙ", "ㅗㅣ":"ㅚ", "ㅜㅓ":"ㅝ", "ㅜㅔ":"ㅞ", "ㅜㅣ":"ㅟ", "ㅡㅣ":"ㅢ"]
        let engToKor: [Character: Character] = [
            "q": "ㅂ", "w": "ㅈ", "e": "ㄷ", "r": "ㄱ", "t": "ㅅ",
            "y": "ㅛ", "u": "ㅕ", "i": "ㅑ", "o": "ㅐ", "p": "ㅔ",
            "a": "ㅁ", "s": "ㄴ", "d": "ㅇ", "f": "ㄹ", "g": "ㅎ",
            "h": "ㅗ", "j": "ㅓ", "k": "ㅏ", "l": "ㅣ",
            "z": "ㅋ", "x": "ㅌ", "c": "ㅊ", "v": "ㅍ", "b": "ㅠ", "n": "ㅜ", "m": "ㅡ",
            // 쌍자음 및 이중모음 (Shift)
            "Q": "ㅃ", "W": "ㅉ", "E": "ㄸ", "R": "ㄲ", "T": "ㅆ", "O": "ㅒ", "P": "ㅖ",
            // Shift가 늦게 해제된 경우를 대비한 나머지 대문자 자판 매핑
            "Y": "ㅛ", "U": "ㅕ", "I": "ㅑ",
            "A": "ㅁ", "S": "ㄴ", "D": "ㅇ", "F": "ㄹ", "G": "ㅎ",
            "H": "ㅗ", "J": "ㅓ", "K": "ㅏ", "L": "ㅣ",
            "Z": "ㅋ", "X": "ㅌ", "C": "ㅊ", "V": "ㅍ", "B": "ㅠ", "N": "ㅜ", "M": "ㅡ"
        ]

        var result = ""
        var cho = ""
        var jung = ""
        var jong = ""

        func commit(c: String, ju: String, jo: String) {
            if !c.isEmpty && !ju.isEmpty {
                let cIdx = chos.firstIndex(of: Character(c)) ?? 0
                let juIdx = jungs.firstIndex(of: Character(ju)) ?? 0
                let joIdx = jo.isEmpty ? 0 : (jongs.firstIndex(of: Character(jo)) ?? 0)
                let uni = ((cIdx * 21) + juIdx) * 28 + joIdx + 0xAC00
                if let scalar = UnicodeScalar(uni) { result.append(Character(scalar)) }
            } else { result += c + ju + jo }
        }

        let chars = Array(englishText)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            guard let korChar = engToKor[c] else {
                commit(c: cho, ju: jung, jo: jong)
                cho = ""; jung = ""; jong = ""
                result.append(c)
                i += 1
                continue
            }
            let kor = String(korChar)
            let isVowel = jungs.contains(korChar)

            if !isVowel {
                if cho.isEmpty { cho = kor }
                else if jung.isEmpty {
                    commit(c: cho, ju: jung, jo: jong)
                    cho = kor; jung = ""; jong = ""
                } else {
                    var nextIsVowel = false
                    if i + 1 < chars.count, let n = engToKor[chars[i+1]], jungs.contains(n) { nextIsVowel = true }
                    if nextIsVowel {
                        commit(c: cho, ju: jung, jo: jong)
                        cho = kor; jung = ""; jong = ""
                    } else {
                        if jong.isEmpty { jong = kor }
                        else if let combined = doubleJongs[jong + kor] { jong = combined }
                        else {
                            commit(c: cho, ju: jung, jo: "")
                            cho = kor; jung = ""; jong = ""
                        }
                    }
                }
            } else {
                if cho.isEmpty || jong.isEmpty {
                    if jung.isEmpty { jung = kor }
                    else if let combined = doubleJungs[jung + kor] { jung = combined }
                    else {
                        commit(c: cho, ju: jung, jo: "")
                        cho = ""; jung = kor; jong = ""
                    }
                } else {
                    let splitJongs: [String: (String, String)] = ["ㄳ":("ㄱ","ㅅ"), "ㄴㅈ":("ㄴ","ㅈ"), "ㄶ":("ㄴ","ㅎ"), "ㄺ":("ㄹ","ㄱ"), "ㄻ":("ㄹ","ㅁ"), "ㄼ":("ㄹ","ㅂ"), "ㄽ":("ㄹ","ㅅ"), "ㄾ":("ㄹ","ㅌ"), "ㄿ":("ㄹ","ㅍ"), "ㅀ":("ㄹ","ㅎ"), "ㅄ":("ㅂ","ㅅ")]
                    if let split = splitJongs[jong] {
                        commit(c: cho, ju: jung, jo: split.0)
                        cho = split.1; jung = kor; jong = ""
                    } else {
                        commit(c: cho, ju: jung, jo: "")
                        cho = jong; jung = kor; jong = ""
                    }
                }
            }
            i += 1
        }
        commit(c: cho, ju: jung, jo: jong)
        return result
    }

    private func convertToEn(_ koreanText: String) -> String {
        let engMap: [Character: String] = ["ㅂ":"q", "ㅈ":"w", "ㄷ":"e", "ㄱ":"r", "ㅅ":"t", "ㅛ":"y", "ㅕ":"u", "ㅑ":"i", "ㅐ":"o", "ㅔ":"p", "ㅁ":"a", "ㄴ":"s", "ㅇ":"d", "ㄹ":"f", "ㅎ":"g", "ㅗ":"h", "ㅓ":"j", "ㅏ":"k", "ㅣ":"l", "ㅋ":"z", "ㅌ":"x", "ㅊ":"c", "ㅍ":"v", "ㅠ":"b", "ㅜ":"n", "ㅡ":"m", "ㅃ":"Q", "ㅉ":"W", "ㄸ":"E", "ㄲ":"R", "ㅆ":"T", "ㅒ":"O", "ㅖ":"P"]
        let doubleJongsMap: [Character: String] = ["ㄳ":"rt", "ㄵ":"sw", "ㄶ":"sg", "ㄺ":"fr", "ㄻ":"fa", "ㄼ":"fq", "ㄽ":"ft", "ㄾ":"fx", "ㄿ":"fv", "ㅀ":"fg", "ㅄ":"qt"]
        let doubleJungsMap: [Character: String] = ["ㅘ":"hk", "ㅙ":"ho", "ㅚ":"hl", "ㅝ":"nj", "ㅞ":"np", "ㅟ":"nl", "ㅢ":"ml"]

        var result = ""
        for char in koreanText {
            let scalar = char.unicodeScalars.first?.value ?? 0
            if scalar >= 0xAC00 && scalar <= 0xD7A3 {
                let index = Int(scalar) - 0xAC00
                let choIdx = index / (21 * 28); let jungIdx = (index % (21 * 28)) / 28; let jongIdx = index % 28

                let chos = Array("ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ")
                let jungs = Array("ㅏㅐㅑㅒㅓㅔㅕㅖㅗㅘㅙㅚㅛㅜㅝㅞㅟㅠㅡㅢㅣ")
                let jongs = Array(" ㄱㄲㄳㄴㄵㄶㄷㄹㄺㄻㄼㄽㄾㄿㅀㅁㅂㅄㅅㅆㅇㅈㅊㅋㅌㅍㅎ")

                result += engMap[chos[choIdx]] ?? ""
                result += doubleJungsMap[jungs[jungIdx]] ?? (engMap[jungs[jungIdx]] ?? "")
                if jongIdx > 0 { result += doubleJongsMap[jongs[jongIdx]] ?? (engMap[jongs[jongIdx]] ?? "") }
            } else {
                if let doubleJung = doubleJungsMap[char] { result += doubleJung }
                else if let doubleJong = doubleJongsMap[char] { result += doubleJong }
                else if let single = engMap[char] { result += single }
                else { result += String(char) }
            }
        }
        return result
    }
}
