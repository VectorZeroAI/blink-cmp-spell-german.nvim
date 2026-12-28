#pragma once

#include <filesystem>
#include <string>
#include <vector>

namespace blink_nuspell {

struct WordEntry {
    std::string folded;
    std::string surface;
};

// A Unicode-normalized, case-folded prefix index over the lexical entries in a
// Hunspell .dic file. Affix-generated forms are intentionally left to Nuspell
// for spelling validation/suggestions; the .dic index contains base entries.
class WordIndex {
public:
    static WordIndex load(const std::filesystem::path& aff_path);

    std::vector<std::string> complete(const std::string& prefix, std::size_t limit) const;
    std::size_t size() const noexcept { return entries_.size(); }

    static std::string fold(const std::string& utf8);

private:
    explicit WordIndex(std::vector<WordEntry> entries) : entries_(std::move(entries)) {}
    std::vector<WordEntry> entries_;
};

} // namespace blink_nuspell
