#pragma once

#include <filesystem>
#include <fstream>
#include <stdexcept>
#include <string>
#include <unordered_set>
#include <vector>

namespace nuspell {
class Dictionary {
public:
    void load_aff_dic(const std::filesystem::path& aff) {
        if (!std::filesystem::is_regular_file(aff)) {
            throw std::runtime_error("mock dictionary aff not found");
        }
        valid_ = {"Straße", "Haus", "Hausboot", "Haustür", "Mädchen", "slash/word"};
    }

    bool spell(const std::string& word) const {
        return valid_.find(word) != valid_.end();
    }

    void suggest(const std::string& word, std::vector<std::string>& output) const {
        if (spell(word)) {
            throw std::runtime_error("suggest() must not run for a correctly spelled word");
        }
        output.clear();
        if (word == "Strasse") output = {"Straße", "Strasse"};
        else if (word == "Huas") output = {"Haus"};
    }

private:
    std::unordered_set<std::string> valid_;
};
} // namespace nuspell
