//
//  TextNormalizer+Context.swift
//  mimika-ai-voice-studio
//
//  Decides whether a match really means what its table says. "no." is usually an answer, "Um" is not micrometers, and "5 pm" is a time. Each rule looks at the words on either side of the match.

import Foundation

nonisolated extension TextNormalizer {

    // MARK: - Reading the neighbors

    /// The text on both sides of one match.
    struct Neighbors {
        let before: Substring
        let after: Substring

        init(_ range: NSRange, in s: String) {
            let r = Range(range, in: s) ?? s.endIndex..<s.endIndex
            before = s[..<r.lowerBound]
            after = s[r.upperBound...]
        }

        /// First character after the match, past any spaces but not past a line break.
        var next: Character? { after.first { $0 != " " && $0 != "\t" } }
        var nextIsDigit: Bool { next.map { $0.isASCII && $0.isNumber } ?? false }
        var nextIsUppercase: Bool { next?.isUppercase ?? false }
        var nextIsLowercase: Bool { next?.isLowercase ?? false }
        /// Nothing else is on this line, so a period here ends a sentence.
        var endsLine: Bool { next == nil || next == "\n" }
        var previousIsDigit: Bool { before.last { $0 != " " && $0 != "\t" }?.isNumber ?? false }

        /// The nearest word on each side when only spaces or a hyphen lie between, else an empty string.
        var previousWord: String {
            let trimmed = before.reversed().drop { $0 == " " || $0 == "-" }
            return String(trimmed.prefix { $0.isLetter || $0 == "'" }.reversed())
        }
        var nextWord: String {
            String(after.drop { $0 == " " || $0 == "-" }.prefix { $0.isLetter || $0 == "'" })
        }

        /// A neighbor is a plain all caps word, so this one is probably emphasis too. "TELL US NOW" is not about a country.
        var isShouting: Bool {
            [previousWord, nextWord].contains {
                $0.count > 1 && $0 == $0.uppercased() && domainTerms[$0] == nil && !spokenAcronyms.contains($0)
            }
        }
    }

    // MARK: - Abbreviations

    /// Abbreviations that mean something else in front of a number. "Rev. 2" is not a reverend.
    private static let abbreviationsBeforeDigit = ["no": "number", "rev": "revision", "col": "column", "gen": "generation"]

    /// Words that show "Jan." or "Mar." is a month and not a name or a word.
    private static let monthLeadIns: Set<String> = ["in", "since", "until", "till", "last", "next", "this", "early", "late", "mid", "during"]

    /// A house number and a street name, as in "123 Oak" before "Dr."
    private static let streetAddress = try! NSRegularExpression(
        pattern: "\\b\\d+\\s+(?:[NSEW]\\.?\\s+)?(?:[A-Z][a-z][\\w']*\\s+){1,3}$", options: []
    )

    /// Capitalized words that start a new sentence, so a period before one is a real stop. "Acme Corp. She left" is two sentences, and "Acme Corp. Tower" is one name.
    private static let sentenceStarters: Set<String> = [
        "I", "A", "An", "The", "It", "He", "She", "They", "We", "You", "There", "This", "That", "These", "Those", "Then", "But", "And", "So", "If", "When",
        "My", "His", "Her", "Our", "Your", "Their", "What", "Who", "Why", "How", "Where", "Now", "No", "Yes", "Come", "Turn", "Go", "Please",
    ]
    /// These sit in front of a name, so a capital after one never starts a sentence.
    private static let titles: Set<String> = [
        "dr", "mr", "mrs", "ms", "prof", "gen", "gov", "sgt", "cpl", "lcpl", "lt", "col", "capt", "cmdr", "adm", "rev", "st", "mt", "vs", "no", "fig", "pt",
    ]
    /// Capitalized words that can come right before "St." or "Dr." without being a street name.
    private static let notStreetNames: Set<String> = [
        "Mount", "Port", "Fort", "East", "West", "North", "South", "Old", "New", "In", "At", "From", "To", "Near", "Visit", "On", "For", "With", "By",
        "Hello", "Hi", "Hey", "Thanks", "Ask", "See", "Call", "Good", "Dear", "Is", "Was", "Did", "Does", "Will", "Can", "Has", "Like", "As",
    ]

    /// The spoken form of one abbreviation, or nil to leave the text as it is. `raw` includes the period and `expansion` is what the table says.
    static func spokenAbbreviation(_ raw: String, expansion: String, near n: Neighbors) -> String? {
        let key = raw.dropLast().lowercased()
        let isAllCaps = raw == raw.uppercased()
        var spoken = expansion
        // These can sit right before a new sentence, so the period has to survive when a capital follows.
        var mayEndSentence = key == "etc" || key == "ave" || key == "blvd" || (!titles.contains(key) && sentenceStarters.contains(n.nextWord))

        if n.nextIsDigit, let numbered = abbreviationsBeforeDigit[key] {
            spoken = numbered
        } else {
            switch key {
            case "no":
                return nil
            case "min" where n.previousIsDigit:
                // "5 min." is a time. The unit step speaks it, so only the stray period goes.
                return n.endsLine || n.nextIsUppercase ? nil : String(raw.dropLast())
            case "min" where ["a", "one", "another", "last"].contains(n.previousWord.lowercased()) && !n.nextIsDigit && n.nextWord != "of":
                spoken = "minute"
            case "min", "max":
                guard n.nextIsDigit || n.nextIsLowercase else { return nil }
            case "ms":
                // "He has MS. It is hard." is not a person, but "MS. SMITH" is.
                guard raw.first == "M", n.nextIsUppercase, !n.previousIsDigit, !isAllCaps || n.nextWord == n.nextWord.uppercased() else { return nil }
            case "gen" where ["X", "Y", "Z", "Alpha"].contains(n.nextWord):
                spoken = "Generation"
            case "rev":
                guard raw.first == "R" else { return nil }
            case "apt":
                guard n.nextIsDigit || (n.nextIsUppercase && n.nextWord.count == 1) else { return nil }
            case "fig", "pt":
                guard n.nextIsDigit else { return nil }
            case "mt":
                guard n.nextIsUppercase else { return nil }
            case "jan", "mar":
                guard n.nextIsDigit || n.previousIsDigit || monthLeadIns.contains(n.previousWord.lowercased()) else { return nil }
            case "apr" where isAllCaps, "est" where isAllCaps:
                guard n.nextIsDigit else { return nil }
            case "st" where !n.nextIsUppercase || followsStreetAddress(n) || (followsStreetName(n) && sentenceStarters.contains(n.nextWord)):
                spoken = "Street"
                mayEndSentence = true
            case "dr" where followsStreetAddress(n) || (followsStreetName(n) && (!n.nextIsUppercase || sentenceStarters.contains(n.nextWord))):
                spoken = "Drive"
                mayEndSentence = true
            default:
                break
            }
        }
        if n.endsLine || (mayEndSentence && n.nextIsUppercase) { return spoken + "." }
        return n.after.first?.isNumber == true ? spoken + " " : spoken
    }

    /// A name such as "Oak" comes right before, with no comma. Sentence openers and greetings do not count.
    private static func followsStreetName(_ n: Neighbors) -> Bool {
        let word = n.previousWord
        return word.count > 2 && word != word.uppercased() && word.first?.isUppercase == true && !sentenceStarters.contains(word) && !notStreetNames.contains(word)
    }

    private static func followsStreetAddress(_ n: Neighbors) -> Bool {
        let before = String(n.before)
        return streetAddress.firstMatch(in: before, range: NSRange(before.startIndex..., in: before)) != nil
    }

    // MARK: - Numbers with units

    /// Words that may follow "in" when it means inches. Before any other word it is the preposition, as in "born in 1985 in Ohio".
    private static let inchFollowers: Set<String> = [
        "tall", "wide", "long", "deep", "thick", "high", "by", "x", "of", "diameter",
    ]
    /// Things sized in inches. "A 27 in monitor" is "a twenty-seven inch monitor".
    private static let inchSizedThings: Set<String> = ["screen", "monitor", "display", "tv", "pipe", "laptop", "tablet"]

    /// Common video and game frame rates. Any other "fps" number is a speed in feet per second.
    private static let frameRates: Set<String> = [
        "10", "12", "15", "23.976", "24", "25", "29.97", "30", "48", "50", "59.94", "60", "72", "75", "90", "100", "120", "144", "165", "240", "360",
    ]

    /// The spoken form when a number and "unit" do not mean the unit in the table, or nil when they do. Returning `whole` leaves the text for the later number steps.
    static func specialUnitReading(number: String, unit: String, whole: String, near n: Neighbors) -> String? {
        let words = NumberToWords.cardinal(number)
        switch unit.lowercased() {
        case "in":
            // "5 in." with its period is always a length.
            guard !whole.hasSuffix("."), let first = n.after.first, first == " " || first == "-", let next = n.next, next.isLetter || next.isNumber || next == "-" else { return nil }
            if inchSizedThings.contains(n.nextWord.lowercased()) { return "\(words) inch" }
            // "6 ft 2 in and" is a height.
            if n.after.hasPrefix(" high school") { return whole }
            return inchFollowers.contains(n.nextWord.lowercased()) || ["ft", "feet", "foot"].contains(n.previousWord.lowercased()) ? nil : whole
        case "g" where unit == "G":
            return "\(words) G"
        case "m" where unit == "M" && !whole.contains(" "):
            return "\(words) million"
        case "us" where unit != "us", "pc" where unit != "pc", "ma" where unit != "mA" && unit != "ma":
            return whole
        case "hr", "hrs", "min", "mins", "sec", "secs":
            // "3 HR people" is a department.
            return unit == unit.uppercased() ? whole : nil
        case "ml" where unit == "ML" && n.nextIsLowercase && n.nextWord != "of":
            return whole
        case "v" where unit == "v" && whole.hasSuffix(" v") && n.after.first == " " && n.nextIsDigit:
            return "\(words) versus"
        case "fps" where frameRates.contains(number):
            return "\(words) frames per second"
        default:
            return nil
        }
    }

    // MARK: - Units with no number

    /// Units that count only in this exact spelling. "Oz" is a place, "Ma" is a parent, and "Ms Smith" is a person.
    private static let exactUnitSpellings: [String: Set<String>] = [
        "um": ["um"], "mm": ["mm"], "ma": ["mA"], "ms": ["ms"], "ns": ["ns"], "nm": ["nm"], "gal": ["gal"],
        "oz": ["oz"], "atm": ["atm"], "ppt": ["ppt"], "db": ["db", "dB"],
    ]

    /// Units that are also everyday words. They count only after one of `unitLeadIns`, as in "measured in mm".
    private static let everydayUnits: Set<String> = ["um", "mm", "gal", "atm", "ppt"]
    private static let unitLeadIns: Set<String> = ["in", "into", "per", "many", "few", "several"]

    static func isStandaloneUnit(_ raw: String, near n: Neighbors) -> Bool {
        let key = raw.lowercased()
        if let spellings = exactUnitSpellings[key], !spellings.contains(raw) { return false }
        guard everydayUnits.contains(key) else { return true }
        // "born in um, Ohio"
        if key == "um", n.after.first == "," { return false }
        return unitLeadIns.contains(n.previousWord.lowercased())
    }

    // MARK: - Domain terms

    /// Terms that are also everyday words in capitals. "Do it only IF you must" is emphasis, but "the IF stage" is a radio part.
    private static let everydayTerms: Set<String> = [
        "IF", "SEE", "DID", "PAN", "IMP", "TIN", "MOP", "SOW", "INC", "COG", "LO", "COM", "ETC",
    ]
    private static let articles: Set<String> = ["a", "an", "the", "this", "that", "each", "per"]

    /// Words that can come before "US" when it is the pronoun, said with force.
    private static let pronounLeadIns: Set<String> = [
        "tell", "help", "give", "let", "for", "with", "of", "to", "between", "join", "show", "send", "trust", "both", "all", "about",
    ]

    /// Words that show "IT" is a department and not a pronoun.
    private static let techFollowers: Set<String> = [
        "department", "team", "guy", "guys", "support", "security", "admin", "staff", "manager", "professional", "specialist", "consultant",
    ]

    /// Small words that can follow the pronoun. Any other word means the country, as in "visas for US citizens".
    private static let pronounFollowers: Set<String> = [
        "and", "or", "but", "that", "if", "when", "to", "in", "on", "at", "now", "the", "a", "as", "because", "what", "how", "why", "who", "where",
        "is", "was", "this", "here", "there", "again", "more", "all", "not", "alone", "too", "about", "out", "up", "down", "back", "from", "with",
    ]

    private static func isCountry(_ n: Neighbors) -> Bool {
        let before = n.previousWord
        // "The US GDP" has a capital neighbor and is not shouting.
        if before != before.uppercased(), articles.contains(before.lowercased()) || before == "in" { return true }
        if n.isShouting { return false }
        guard pronounLeadIns.contains(before.lowercased()) else { return true }
        return n.nextIsLowercase && !pronounFollowers.contains(n.nextWord)
    }

    static func isDomainTerm(_ term: String, near n: Neighbors) -> Bool {
        if everydayTerms.contains(term) {
            let word = n.previousWord
            return articles.contains(word.lowercased()) && (word.count == 1 || word != word.uppercased()) && !n.isShouting
        }
        switch term {
        case "US": return isCountry(n)
        case "IT": return techFollowers.contains(n.nextWord.lowercased()) || (n.previousWord == "in" && n.nextWord.isEmpty)
        default: return true
        }
    }

    /// Words that show "IV" is a drip and not independent verification.
    private static let dripFollowers: Set<String> = ["drip", "bag", "line", "fluid", "fluids", "needle", "pole", "antibiotics"]

    private static let dripLeadIns: Set<String> = [
        "an", "my", "his", "her", "your", "our", "their", "another", "start", "stop", "check", "remove", "get", "give", "push", "hang", "need", "needs",
    ]

    static func isDrip(_ term: String, near n: Neighbors) -> Bool {
        term == "IV" && (dripLeadIns.contains(n.previousWord.lowercased()) || dripFollowers.contains(n.nextWord.lowercased()))
    }

    // MARK: - Roman numerals

    private static let romanNumerals = [
        "II": 2, "III": 3, "IV": 4, "VI": 6, "VII": 7, "VIII": 8, "IX": 9, "XI": 11, "XII": 12, "XIII": 13, "XIV": 14,
        "XV": 15, "XVI": 16, "XVII": 17, "XVIII": 18, "XIX": 19, "XX": 20, "XXI": 21,
    ]
    private static let romanPattern = try! NSRegularExpression(
        pattern: "\\b([A-Z][a-z]+)\\s+(" + romanNumerals.keys.sorted { $0.count > $1.count }.joined(separator: "|") + ")\\b", options: []
    )
    /// Kings, queens and popes. "Louis XIV" is "Louis the fourteenth", but "Rocky IV" is "Rocky four".
    private static let regnalNames: Set<String> = [
        "Louis", "Henry", "Charles", "George", "Edward", "Richard", "William", "James", "Elizabeth", "Philip", "Paul", "Pius", "Benedict",
        "Alexander", "Catherine", "Nicholas", "Napoleon", "Frederick", "Leo", "Gregory", "Innocent", "Ramses", "Ptolemy", "Mary",
    ]

    /// A capitalized word has to come first. "The IV team" and "My IV" are left for the domain step.
    static func expandRomanNumerals(_ text: String) -> String {
        replace(text, romanPattern) { m, s in
            let whole = group(m, 0, in: s) ?? ""
            guard let name = group(m, 1, in: s), let value = group(m, 2, in: s).flatMap({ numeral in romanNumerals[numeral].map { (numeral: numeral, number: $0) } }),
                  !articles.contains(name.lowercased()), !isDrip(value.numeral, near: Neighbors(m.range(at: 2), in: s)) else { return whole }
            return regnalNames.contains(name) ? "\(name) the \(NumberToWords.ordinal(value.number))" : "\(name) \(NumberToWords.cardinal(value.number))"
        }
    }

    // MARK: - Clock times with am and pm

    private static let clockPattern = try! NSRegularExpression(
        pattern: "(?<![\\w.:$€£])(1[0-2]|0?[1-9])(?::([0-5]\\d)(?::([0-5]\\d))?)?\\s*([ap]m)\\b", options: .caseInsensitive
    )

    /// "5 PM" becomes "five pm" before the unit and domain steps can call it picometers or a program manager. Morning is spelled "A.M." because the voice reads a bare "am" as the word.
    static func expandClockTimes(_ text: String) -> String {
        replace(text, clockPattern) { m, s in
            guard let hour = group(m, 1, in: s), let suffix = group(m, 4, in: s)?.lowercased() else { return group(m, 0, in: s) ?? "" }
            // At the end of a sentence the period is already there.
            let morning = Neighbors(m.range, in: s).after.first == "." ? "A.M" : "A.M."
            let half = suffix == "am" ? morning : suffix
            let spoken = NumberToWords.cardinal(hour)
            let seconds = group(m, 3, in: s).flatMap { Int($0) }.map { " \(NumberToWords.cardinal($0))" } ?? ""
            guard let minuteText = group(m, 2, in: s), let minutes = Int(minuteText), minutes > 0 || !seconds.isEmpty else { return "\(spoken) \(half)" }
            return "\(spoken) \(minutes < 10 ? "oh " : "")\(NumberToWords.cardinal(minutes))\(seconds) \(half)"
        }
    }

    // MARK: - Dates and slashes

    private static let datePattern = try! NSRegularExpression(
        pattern: "(?<![\\w/])(\\d{1,2})/(\\d{1,2})/(\\d{4}|\\d{2})(?![\\w/])", options: []
    )
    private static let months = [
        "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December",
    ]

    /// "7/4/2026" becomes "July fourth, twenty twenty-six". Month first, unless the first number cannot be a month.
    static func expandDates(_ text: String) -> String {
        replace(text, datePattern) { m, s in
            let whole = group(m, 0, in: s) ?? ""
            guard var month = group(m, 1, in: s).flatMap({ Int($0) }), var day = group(m, 2, in: s).flatMap({ Int($0) }),
                  let yearText = group(m, 3, in: s), var year = Int(yearText) else { return whole }
            if month > 12 { swap(&month, &day) }
            guard (1...12).contains(month), (1...31).contains(day) else { return whole }
            if yearText.count == 2 { year += year < 50 ? 2000 : 1900 }
            return "\(months[month - 1]) \(NumberToWords.ordinal(day)), \(yearWords(year))"
        }
    }

    private static let monthDayPattern = try! NSRegularExpression(
        pattern: "\\b(" + months.joined(separator: "|") + ") (\\d{1,2})(?:\\s?[-\u{2013}]\\s?(\\d{1,2}))?(?![\\w:/%]|[-\u{2013}.,]\\d)", options: []
    )
    /// Words after a number that show it counts something. "August 30 million" is not a date, and neither is "June 12 students".
    private static let countedWords: Set<String> = [
        "hundred", "thousand", "million", "billion", "trillion", "percent", "people", "men", "women", "children", "feet", "more", "other",
    ]
    /// Words that end in "s" and still follow a date, as in "January 5 is a Monday".
    private static let dateVerbs: Set<String> = [
        "is", "was", "has", "as", "does", "this", "works", "falls", "comes", "starts", "begins", "ends", "marks", "seems", "looks", "gets",
    ]

    /// "January 5" becomes "January fifth", and "March 1-5" becomes "March first to fifth".
    static func expandMonthDays(_ text: String) -> String {
        replace(text, monthDayPattern) { m, s in
            let whole = group(m, 0, in: s) ?? ""
            guard let month = group(m, 1, in: s), let day = group(m, 2, in: s).flatMap({ Int($0) }), (1...31).contains(day) else { return whole }
            let n = Neighbors(m.range, in: s)
            let isDescribing = articles.contains(n.previousWord.lowercased())
            if n.nextIsLowercase, !isDescribing, !dateVerbs.contains(n.nextWord), countedWords.contains(n.nextWord) || n.nextWord.hasSuffix("s") { return whole }
            let start = "\(month) \(NumberToWords.ordinal(day))"
            guard let last = group(m, 3, in: s).flatMap({ Int($0) }) else { return start }
            return (1...31).contains(last) ? "\(start) to \(NumberToWords.ordinal(last))" : whole
        }
    }

    /// Words that show "7/10" is a score.
    private static let ratingLeadIns: Set<String> = ["rated", "it", "score", "scored", "solid", "a", "an"]

    /// Two numbers with a slash are a fraction only when they look like one. "24/7", "9/11", "50/50" and "12/25" are read as two numbers.
    static func spokenSlashPair(_ num: Int, _ den: Int, near n: Neighbors) -> String {
        let pair = "\(NumberToWords.cardinal(num)) \(NumberToWords.cardinal(den))"
        // "Meet me on 3/4" is a date.
        if ["on", "until", "since"].contains(n.previousWord.lowercased()), n.nextWord != "of", (1...12).contains(num), (1...31).contains(den) {
            return "\(months[num - 1]) \(NumberToWords.ordinal(den))"
        }
        let isRating = [5, 10, 100].contains(den) && num < den && n.nextWord != "scale"
            && (n.nextWord.lowercased().hasPrefix("star") || ratingLeadIns.contains(n.previousWord.lowercased()))
        if isRating { return "\(NumberToWords.cardinal(num)) out of \(NumberToWords.cardinal(den))" }
        if num == den {
            return [5, 10, 100].contains(num) ? "\(NumberToWords.cardinal(num)) out of \(NumberToWords.cardinal(den))" : pair
        }
        let isProper = num > 0 && num < den && ((2...10).contains(den) || [12, 16, 32, 64, 100].contains(den) || (num == 1 && den % 5 == 0))
        let isImproper = num > den && num <= 9 && (2...8).contains(den)
        guard isProper || isImproper else { return pair }

        let fraction: String
        if let named = fractionNames[[num, den]] {
            fraction = named
        } else if den == 2 {
            fraction = "\(NumberToWords.cardinal(num)) halves"
        } else {
            fraction = "\(NumberToWords.cardinal(num)) \(NumberToWords.ordinal(den))\(num > 1 ? "s" : "")"
        }
        // "2 1/2" is "two and one half".
        return isProper && n.previousIsDigit && n.before.last == " " ? "and \(fraction)" : fraction
    }

    // MARK: - Signs that belong to a name or number

    /// Pairs of pattern and replacement, applied in order.
    private static let attachedSigns: [(pattern: String, replacement: String)] = [
        ("\\b([Cc])\\+\\+", "$1 plus plus"),
        ("\\b([CF])#", "$1 sharp"),
        ("(?<!\\w)#(?=\\d)", "number "),
        ("\\bAT&T\\b", "A.T. and T"),
        ("\\b([A-Z])&([A-Z])\\b", "$1 and $2"),
        ("(?<=\\d)\\+(?=\\d)", " plus "),
        ("(?<=\\d)=(?=\\d)", " equals "),
        // "$20/month"
        ("([$€£][\\d.]+)/(?=[A-Za-z])", "$1 per "),
        // "5:30:15" keeps its first colon for the time step.
        ("(?<![\\w:.])(\\d{1,2}:\\d{2}):(\\d{2})(?![\\w:]|\\s*[AaPp][Mm]\\b)", "$1 $2"),
        // "John 3:5" is a verse, and any other "16:9" is a ratio.
        ("(?<=[A-Z][a-z]{2,15} )(\\d{1,3}):(\\d|\\d{3})(?![\\w:])", "$1 $2"),
        ("(?<![\\w:.])(\\d{1,6}):(\\d|\\d{3})(?![\\w:])", "$1 to $2"),
    ]

    static func expandAttachedSigns(_ text: String) -> String {
        attachedSigns.reduce(text) { $0.replacingOccurrences(of: $1.pattern, with: $1.replacement, options: .regularExpression) }
    }

    /// `5'10"` is "5 foot 10". Runs before the quote marks are stripped.
    static func expandHeights(_ text: String) -> String {
        text.replacingOccurrences(of: "(?<![\\w.])(\\d)['\u{2019}\u{2032}]\\s?(\\d{1,2})(?:[\"\u{201D}\u{2033}]|(?!\\w))", with: "$1 foot $2", options: .regularExpression)
    }

    // MARK: - Digits read one at a time

    private static let phonePattern = try! NSRegularExpression(
        pattern: "(?<![\\w-])(?:(1)[-. ])?\\(?(\\d{3})\\)?[-. ](\\d{3})[-.](\\d{4})(?![\\w-])", options: []
    )
    private static let versionPattern = try! NSRegularExpression(
        pattern: "(?<![\\w.])\\d+(?:\\.\\d+){2,}(?![\\w])", options: []
    )

    /// Phone numbers are read digit by digit with a short pause between groups, and "2.0.1" is "two point zero point one".
    static func expandDottedAndPhoneNumbers(_ text: String) -> String {
        let phones = replace(text, phonePattern) { m, s in
            (1...4).compactMap { group(m, $0, in: s) }
                .map { $0.compactMap { $0.wholeNumberValue }.map { NumberToWords.cardinal($0) }.joined(separator: " ") }
                .joined(separator: ", ")
        }
        return replace(phones, versionPattern) { m, s in
            (group(m, 0, in: s) ?? "").split(separator: ".").map { NumberToWords.cardinal(String($0)) }.joined(separator: " point ")
        }
    }
}
