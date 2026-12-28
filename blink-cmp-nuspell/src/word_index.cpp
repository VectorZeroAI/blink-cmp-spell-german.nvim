#include "word_index.hpp"

#include <unicode/ucnv.h>
#include <unicode/uchar.h>
#include <unicode/normalizer2.h>
#include <unicode/stringpiece.h>
#include <unicode/unistr.h>

#include <algorithm>
#include <cstdint>
#include <fstream>
#include <limits>
#include <stdexcept>
#include <string_view>
#include <unordered_set>
#include <utility>

namespace fs = std::filesystem;

namespace blink_nuspell {
namespace {

constexpr std::size_t kMaxDictionaryBytes = 512u * 1024u * 1024u;

std::string trim_ascii(std::string value) {
    const auto first = value.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return {};
    const auto last = value.find_last_not_of(" \t\r\n");
    return value.substr(first, last - first + 1);
}

std::string read_file(const fs::path& path) {
    std::ifstream input(path, std::ios::binary);
    if (!input) {
        throw std::runtime_error("cannot open dictionary file: " + path.string());
    }

    input.seekg(0, std::ios::end);
    const auto end = input.tellg();
    if (end < 0 || static_cast<std::uintmax_t>(end) > kMaxDictionaryBytes) {
        throw std::runtime_error("dictionary file is too large: " + path.string());
    }
    std::string bytes(static_cast<std::size_t>(end), '\0');
    input.seekg(0, std::ios::beg);
    if (!bytes.empty() && !input.read(bytes.data(), static_cast<std::streamsize>(bytes.size()))) {
        throw std::runtime_error("failed reading dictionary file: " + path.string());
    }
    return bytes;
}

std::string aff_encoding(const fs::path& aff_path) {
    std::ifstream input(aff_path, std::ios::binary);
    if (!input) {
        throw std::runtime_error("cannot open dictionary affix file: " + aff_path.string());
    }

    std::string line;
    while (std::getline(input, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.rfind("\xEF\xBB\xBF", 0) == 0) line.erase(0, 3);
        line = trim_ascii(std::move(line));
        if (line.empty() || line[0] == '#') continue;
        if (line.size() >= 4 && line.compare(0, 4, "SET ") == 0) {
            auto encoding = trim_ascii(line.substr(4));
            if (!encoding.empty()) return encoding;
        } else if (line.size() >= 4 && line.compare(0, 4, "SET\t") == 0) {
            auto encoding = trim_ascii(line.substr(4));
            if (!encoding.empty()) return encoding;
        }
    }

    // UTF-8 is the practical default for modern dictionaries. Legacy
    // dictionaries should declare their encoding with SET in the .aff file.
    return "UTF-8";
}

std::string convert_to_utf8(const std::string& source, const std::string& encoding) {
    if (source.size() > static_cast<std::size_t>(std::numeric_limits<int32_t>::max())) {
        throw std::runtime_error("dictionary exceeds ICU's maximum input size");
    }

    UErrorCode status = U_ZERO_ERROR;
    const auto required = ucnv_convert(
        "UTF-8", encoding.c_str(), nullptr, 0,
        source.data(), static_cast<int32_t>(source.size()), &status
    );
    if (status != U_BUFFER_OVERFLOW_ERROR && U_FAILURE(status)) {
        throw std::runtime_error("cannot decode dictionary using encoding " + encoding +
                                 ": " + u_errorName(status));
    }

    status = U_ZERO_ERROR;
    std::string output(static_cast<std::size_t>(required), '\0');
    const auto written = ucnv_convert(
        "UTF-8", encoding.c_str(), output.data(), required,
        source.data(), static_cast<int32_t>(source.size()), &status
    );
    if (U_FAILURE(status)) {
        throw std::runtime_error("cannot convert dictionary to UTF-8: " + std::string(u_errorName(status)));
    }
    output.resize(static_cast<std::size_t>(written));
    return output;
}

bool has_whitespace_or_control(const std::string& utf8) {
    const auto value = icu::UnicodeString::fromUTF8(
        icu::StringPiece(utf8.data(), static_cast<int32_t>(utf8.size()))
    );
    for (int32_t i = 0; i < value.length();) {
        const UChar32 cp = value.char32At(i);
        i += U16_LENGTH(cp);
        if (u_isUWhiteSpace(cp) || u_iscntrl(cp)) return true;
    }
    return false;
}

// Hunspell separates morphology fields with a TAB. Word flags follow the
// first unescaped slash. A slash in column zero is literal; \/ inside a word
// is also literal and is unescaped before the word enters the index.
std::string parse_dic_word(std::string_view line) {
    auto morph = line.find('\t');
    if (morph == std::string_view::npos) {
        // Hunspell files commonly use TAB before morphology fields. Some
        // generated dictionaries use a space followed by a two-byte tag and
        // colon (for example: "word st:lemma"). Keep ordinary multiword
        // entries out of this index; they are not single-token completions.
        for (std::size_t i = 0; i + 3 < line.size(); ++i) {
            if (line[i] == ' ' && line[i + 3] == ':') {
                morph = i;
                break;
            }
        }
    }
    if (morph != std::string_view::npos) line = line.substr(0, morph);

    std::string word;
    word.reserve(line.size());

    for (std::size_t i = 0; i < line.size(); ++i) {
        const char ch = line[i];
        if (ch != '/') {
            word.push_back(ch);
            continue;
        }

        if (i == 0) {
            word.push_back('/');
            continue;
        }

        std::size_t backslashes = 0;
        for (std::size_t j = i; j > 0 && line[j - 1] == '\\'; --j) ++backslashes;
        if ((backslashes & 1u) == 0u) {
            break; // First unescaped slash separates flags.
        }

        // The escape backslash was already copied. Remove exactly that one.
        if (!word.empty() && word.back() == '\\') word.pop_back();
        word.push_back('/');
    }

    return word;
}


} // namespace

std::string WordIndex::fold(const std::string& utf8) {
    auto input = icu::UnicodeString::fromUTF8(
        icu::StringPiece(utf8.data(), static_cast<int32_t>(utf8.size()))
    );

    UErrorCode status = U_ZERO_ERROR;
    const auto* nfc = icu::Normalizer2::getNFCInstance(status);
    if (U_FAILURE(status) || nfc == nullptr) {
        throw std::runtime_error("ICU NFC normalizer is unavailable");
    }

    icu::UnicodeString normalized;
    nfc->normalize(input, normalized, status);
    if (U_FAILURE(status)) {
        throw std::runtime_error("ICU Unicode normalization failed: " + std::string(u_errorName(status)));
    }
    normalized.foldCase(U_FOLD_CASE_DEFAULT);
    nfc->normalize(normalized, input, status);
    if (U_FAILURE(status)) {
        throw std::runtime_error("ICU Unicode normalization failed: " + std::string(u_errorName(status)));
    }

    std::string output;
    input.toUTF8String(output);
    return output;
}

WordIndex WordIndex::load(const fs::path& aff_path) {
    fs::path dic_path = aff_path;
    dic_path.replace_extension(".dic");

    const auto encoding = aff_encoding(aff_path);
    auto bytes = read_file(dic_path);
    if (bytes.empty()) {
        throw std::runtime_error("dictionary word list is empty: " + dic_path.string());
    }
    auto utf8 = convert_to_utf8(bytes, encoding);
    if (utf8.empty()) {
        throw std::runtime_error("dictionary word list is empty: " + dic_path.string());
    }

    // Stream over string_views rather than materializing a second vector of
    // every line. German dictionaries can contain hundreds of thousands of
    // entries, so keep peak startup memory down.
    std::vector<WordEntry> entries;
    std::size_t start = 0;
    bool first_line = true;
    bool saw_line = false;
    while (start <= utf8.size()) {
        const auto newline = utf8.find('\n', start);
        auto line = std::string_view(
            utf8.data() + start,
            (newline == std::string::npos ? utf8.size() : newline) - start
        );
        if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
        if (first_line && line.size() >= 3 && line.substr(0, 3) == "\xEF\xBB\xBF") {
            line.remove_prefix(3);
        }

        if (first_line) {
            // Hunspell's first .dic line is the approximate entry count.
            first_line = false;
        } else if (!line.empty() && line.front() != '#') {
            auto word = parse_dic_word(line);
            if (!word.empty() && !has_whitespace_or_control(word)) {
                auto folded = fold(word);
                if (!folded.empty()) {
                    entries.push_back(WordEntry{std::move(folded), std::move(word)});
                }
            }
        }

        saw_line = true;
        if (newline == std::string::npos) break;
        start = newline + 1;
    }
    if (!saw_line || first_line || entries.empty()) {
        throw std::runtime_error("dictionary contains no usable words: " + dic_path.string());
    }

    std::sort(entries.begin(), entries.end(), [](const WordEntry& lhs, const WordEntry& rhs) {
        if (lhs.folded != rhs.folded) return lhs.folded < rhs.folded;
        return lhs.surface < rhs.surface;
    });

    entries.erase(std::unique(entries.begin(), entries.end(), [](const WordEntry& lhs, const WordEntry& rhs) {
        return lhs.folded == rhs.folded && lhs.surface == rhs.surface;
    }), entries.end());

    return WordIndex(std::move(entries));
}

std::vector<std::string> WordIndex::complete(const std::string& prefix, std::size_t limit) const {
    std::vector<std::string> result;
    if (prefix.empty() || limit == 0) return result;

    const auto folded_prefix = fold(prefix);
    const auto first = std::lower_bound(
        entries_.begin(), entries_.end(), folded_prefix,
        [](const WordEntry& entry, const std::string& value) {
            return entry.folded < value;
        }
    );

    std::unordered_set<std::string> seen;
    seen.reserve(limit);
    result.reserve(limit);

    for (auto it = first; it != entries_.end(); ++it) {
        if (it->folded.compare(0, folded_prefix.size(), folded_prefix) != 0) break;
        // Avoid returning the token itself under a different casing or an
        // equivalent Unicode spelling (e.g. Straße vs. Strasse). Correction
        // candidates are handled separately by Nuspell and remain available.
        if (it->folded == folded_prefix || !seen.insert(it->folded).second) continue;
        result.push_back(it->surface);
        if (result.size() >= limit) break;
    }

    return result;
}

} // namespace blink_nuspell
