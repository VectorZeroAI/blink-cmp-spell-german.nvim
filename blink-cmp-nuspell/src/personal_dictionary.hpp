#pragma once

#include <filesystem>
#include <string>
#include <unordered_set>
#include <vector>

namespace blink_nuspell {

struct PersonalWordEntry {
    std::string folded;
    std::string surface;
    bool keep_case = false;
    bool forbidden = false;
};

// Neovim/Vim personal spellfile reader. This reads the editable text source
// (*.add), not the generated binary *.add.spl file.
class PersonalDictionary {
public:
    static PersonalDictionary load(const std::vector<std::filesystem::path>& paths);

    bool accepts(const std::string& word) const;
    bool forbids(const std::string& word) const;
    std::vector<std::string> complete(const std::string& prefix, std::size_t limit) const;
    std::size_t size() const noexcept { return entries_.size(); }

private:
    std::vector<PersonalWordEntry> entries_;
    std::vector<PersonalWordEntry> folded_entries_;
    std::vector<PersonalWordEntry> exact_entries_;
    std::unordered_set<std::string> accepted_folded_;
    std::unordered_set<std::string> forbidden_folded_;
    std::unordered_set<std::string> accepted_exact_;
    std::unordered_set<std::string> forbidden_exact_;
};

} // namespace blink_nuspell
