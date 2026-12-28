#include "personal_dictionary.hpp"
#include "word_index.hpp"

#include <unicode/ucnv.h>
#include <unicode/uchar.h>
#include <unicode/unistr.h>
#include <unicode/stringpiece.h>

#include <algorithm>
#include <cstdint>
#include <fstream>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <string_view>
#include <system_error>
#include <utility>

namespace fs = std::filesystem;

namespace blink_nuspell {
namespace {

constexpr std::size_t kMaxPersonalFileBytes = 16u * 1024u * 1024u;
constexpr std::size_t kMaxTotalPersonalBytes = 64u * 1024u * 1024u;

std::string read_file(const fs::path& path) {
    std::ifstream input(path, std::ios::binary);
    if (!input) throw std::runtime_error("cannot open personal spellfile: " + path.string());

    input.seekg(0, std::ios::end);
    const auto end = input.tellg();
    if (end < 0 || static_cast<std::uintmax_t>(end) > kMaxPersonalFileBytes) {
        throw std::runtime_error("personal spellfile is too large: " + path.string());
    }

    std::string bytes(static_cast<std::size_t>(end), '\0');
    input.seekg(0, std::ios::beg);
    if (!bytes.empty() && !input.read(bytes.data(), static_cast<std::streamsize>(bytes.size()))) {
        throw std::runtime_error("failed reading personal spellfile: " + path.string());
    }
    if (bytes.rfind("\xEF\xBB\xBF", 0) == 0) bytes.erase(0, 3);
    return bytes;
}

std::string trim_ascii(std::string value) {
    const auto first = value.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return {};
    const auto last = value.find_last_not_of(" \t\r\n");
    return value.substr(first, last - first + 1);
}

std::string declared_encoding(const std::string& bytes) {
    std::size_t start = 0;
    bool saw_word = false;
    while (start <= bytes.size()) {
        const auto newline = bytes.find('\n', start);
        auto line = std::string_view(
            bytes.data() + start,
            (newline == std::string::npos ? bytes.size() : newline) - start
        );
        if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
        const std::string trimmed = trim_ascii(std::string(line));
        if (!trimmed.empty() && trimmed[0] != '#') {
            if (trimmed.rfind("/encoding=", 0) == 0 && !saw_word) {
                const auto encoding = trim_ascii(trimmed.substr(10));
                if (!encoding.empty()) return encoding;
            } else if (trimmed[0] != '/') {
                saw_word = true;
            }
        }
        if (newline == std::string::npos) break;
        start = newline + 1;
    }
    return "UTF-8";
}

std::string convert_to_utf8(const std::string& source, const std::string& encoding) {
    if (source.size() > static_cast<std::size_t>(std::numeric_limits<int32_t>::max())) {
        throw std::runtime_error("personal spellfile exceeds ICU's maximum input size");
    }

    UErrorCode status = U_ZERO_ERROR;
    const auto required = ucnv_convert(
        "UTF-8", encoding.c_str(), nullptr, 0,
        source.data(), static_cast<int32_t>(source.size()), &status
    );
    if (status != U_BUFFER_OVERFLOW_ERROR && U_FAILURE(status)) {
        throw std::runtime_error("cannot decode personal spellfile using " + encoding +
                                 ": " + u_errorName(status));
    }

    status = U_ZERO_ERROR;
    std::string output(static_cast<std::size_t>(required), '\0');
    const auto written = ucnv_convert(
        "UTF-8", encoding.c_str(), output.data(), required,
        source.data(), static_cast<int32_t>(source.size()), &status
    );
    if (U_FAILURE(status)) {
        throw std::runtime_error("cannot convert personal spellfile to UTF-8: " +
                                 std::string(u_errorName(status)));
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

struct ParsedWord {
    std::string surface;
    bool keep_case = false;
    bool forbidden = false;
};

ParsedWord parse_word_line(std::string line) {
    // Vim's straight word-list format allows trailing whitespace but not
    // inline comments. A slash followed solely by documented flags starts
    // the flag suffix; other slashes are retained as part of the word.
    while (!line.empty() && (line.back() == ' ' || line.back() == '\t')) line.pop_back();
    ParsedWord parsed;

    const auto slash = line.rfind('/');
    if (slash != std::string::npos && slash + 1 < line.size()) {
        const std::string flags = line.substr(slash + 1);
        const bool valid_flags = std::all_of(flags.begin(), flags.end(), [](char ch) {
            return ch == '=' || ch == '?' || ch == '!' || (ch >= '1' && ch <= '9');
        });
        if (valid_flags) {
            line.resize(slash);
            parsed.keep_case = flags.find('=') != std::string::npos;
            parsed.forbidden = flags.find('!') != std::string::npos;
        }
    }

    parsed.surface = std::move(line);
    return parsed;
}

void add_file(std::vector<PersonalWordEntry>& entries, const fs::path& path, std::size_t& total_bytes) {
    std::error_code error;
    if (!fs::exists(path, error)) return; // A new 'spellfile' is created on first zg.
    if (error || !fs::is_regular_file(path, error)) {
        throw std::runtime_error("personal spellfile is not a regular file: " + path.string());
    }

    auto bytes = read_file(path);
    total_bytes += bytes.size();
    if (total_bytes > kMaxTotalPersonalBytes) {
        throw std::runtime_error("combined personal spellfiles exceed 64 MiB");
    }

    const auto encoding = declared_encoding(bytes);
    auto utf8 = convert_to_utf8(bytes, encoding);
    std::size_t start = 0;
    while (start <= utf8.size()) {
        const auto newline = utf8.find('\n', start);
        std::string line = utf8.substr(
            start,
            (newline == std::string::npos ? utf8.size() : newline) - start
        );
        if (!line.empty() && line.back() == '\r') line.pop_back();
        line = trim_ascii(std::move(line));

        if (!line.empty() && line[0] != '#' && line[0] != '/') {
            auto word = parse_word_line(std::move(line));
            if (!word.surface.empty() && !has_whitespace_or_control(word.surface)) {
                const auto folded = WordIndex::fold(word.surface);
                if (!folded.empty()) {
                    entries.push_back(PersonalWordEntry{
                        folded, std::move(word.surface), word.keep_case, word.forbidden
                    });
                }
            }
        }

        if (newline == std::string::npos) break;
        start = newline + 1;
    }
}

} // namespace

PersonalDictionary PersonalDictionary::load(const std::vector<fs::path>& paths) {
    PersonalDictionary result;
    std::size_t total_bytes = 0;
    for (const auto& path : paths) {
        try {
            add_file(result.entries_, path, total_bytes);
        } catch (const std::exception& error) {
            // One malformed or unreadable personal file must not disable the
            // main Hunspell dictionary or the other personal files.
            std::cerr << "blink-cmp-nuspell: ignoring personal spellfile "
                      << path.string() << ": " << error.what() << '\n';
        }
    }

    std::sort(result.entries_.begin(), result.entries_.end(), [](const auto& lhs, const auto& rhs) {
        if (lhs.folded != rhs.folded) return lhs.folded < rhs.folded;
        if (lhs.surface != rhs.surface) return lhs.surface < rhs.surface;
        if (lhs.keep_case != rhs.keep_case) return lhs.keep_case < rhs.keep_case;
        return lhs.forbidden < rhs.forbidden;
    });

    for (const auto& entry : result.entries_) {
        if (entry.keep_case) result.exact_entries_.push_back(entry);
        else result.folded_entries_.push_back(entry);

        if (entry.forbidden) {
            if (entry.keep_case) result.forbidden_exact_.insert(entry.surface);
            else result.forbidden_folded_.insert(entry.folded);
        } else {
            if (entry.keep_case) result.accepted_exact_.insert(entry.surface);
            else result.accepted_folded_.insert(entry.folded);
        }
    }

    std::sort(result.exact_entries_.begin(), result.exact_entries_.end(),
        [](const auto& lhs, const auto& rhs) { return lhs.surface < rhs.surface; });
    return result;
}

bool PersonalDictionary::forbids(const std::string& word) const {
    if (forbidden_exact_.find(word) != forbidden_exact_.end()) return true;
    return forbidden_folded_.find(WordIndex::fold(word)) != forbidden_folded_.end();
}

bool PersonalDictionary::accepts(const std::string& word) const {
    if (forbids(word)) return false;
    if (accepted_exact_.find(word) != accepted_exact_.end()) return true;
    return accepted_folded_.find(WordIndex::fold(word)) != accepted_folded_.end();
}

std::vector<std::string> PersonalDictionary::complete(const std::string& prefix, std::size_t limit) const {
    std::vector<std::string> result;
    if (prefix.empty() || limit == 0) return result;

    const auto folded_prefix = WordIndex::fold(prefix);
    std::unordered_set<std::string> seen;
    seen.reserve(limit);
    result.reserve(limit);

    const auto append = [&](const PersonalWordEntry& entry, bool exact_case) {
        if (result.size() >= limit) return;
        const bool same = exact_case ? entry.surface == prefix : entry.folded == folded_prefix;
        if (same) return;
        if (exact_case) {
            if (forbidden_exact_.find(entry.surface) != forbidden_exact_.end() ||
                forbidden_folded_.find(entry.folded) != forbidden_folded_.end()) return;
        } else if (forbidden_folded_.find(entry.folded) != forbidden_folded_.end() ||
                   forbidden_exact_.find(entry.surface) != forbidden_exact_.end()) {
            return;
        }
        if (seen.insert(entry.surface).second) result.push_back(entry.surface);
    };

    const auto folded_first = std::lower_bound(
        folded_entries_.begin(), folded_entries_.end(), folded_prefix,
        [](const PersonalWordEntry& entry, const std::string& value) {
            return entry.folded < value;
        }
    );
    for (auto it = folded_first; it != folded_entries_.end(); ++it) {
        if (it->folded.compare(0, folded_prefix.size(), folded_prefix) != 0) break;
        append(*it, false);
        if (result.size() >= limit) break;
    }

    const auto exact_first = std::lower_bound(
        exact_entries_.begin(), exact_entries_.end(), prefix,
        [](const PersonalWordEntry& entry, const std::string& value) {
            return entry.surface < value;
        }
    );
    for (auto it = exact_first; it != exact_entries_.end() && result.size() < limit; ++it) {
        if (it->surface.compare(0, prefix.size(), prefix) != 0) break;
        append(*it, true);
    }

    std::sort(result.begin(), result.end(), [](const auto& lhs, const auto& rhs) {
        const auto lhs_folded = WordIndex::fold(lhs);
        const auto rhs_folded = WordIndex::fold(rhs);
        if (lhs_folded != rhs_folded) return lhs_folded < rhs_folded;
        return lhs < rhs;
    });
    return result;
}

} // namespace blink_nuspell
