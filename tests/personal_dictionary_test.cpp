#include "personal_dictionary.hpp"

#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

namespace fs = std::filesystem;

static void write_bytes(const fs::path& path, const std::string& bytes) {
    std::ofstream out(path, std::ios::binary);
    assert(out.good());
    out.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
    assert(out.good());
}

static bool contains(const std::vector<std::string>& values, const std::string& wanted) {
    for (const auto& value : values) if (value == wanted) return true;
    return false;
}

int main() {
    const fs::path root = fs::temp_directory_path() / "blink-cmp-nuspell-personal-test";
    fs::remove_all(root);
    fs::create_directories(root);

    const auto add = root / "de.utf-8.add";
    write_bytes(add,
        "# Neovim personal spellfile\n"
        "/encoding=utf-8\n"
        "/regions=deat\n"
        "Yar\n"
        "NuspellPlugin/?\n"
        "typo/!\n"
        "MyProject/=\n"
        "Hausboot/!\n"
        "a phrase which is not a token\n"
        "/an ignored directive\n"
    );

    auto dictionary = blink_nuspell::PersonalDictionary::load({add});
    assert(dictionary.size() == 5);
    assert(dictionary.accepts("Yar"));
    assert(dictionary.accepts("YAR")); // Default case folding, matching Vim's ordinary entries.
    assert(dictionary.accepts("NuspellPlugin")); // Rare words remain valid.
    assert(dictionary.forbids("typo"));
    assert(!dictionary.accepts("typo"));
    assert(dictionary.forbids("Hausboot")); // A personal bad word overrides a base dictionary entry.
    assert(dictionary.accepts("MyProject"));
    assert(!dictionary.accepts("myproject")); // Keep-case words are exact.
    assert(contains(dictionary.complete("nusp", 10), "NuspellPlugin"));
    assert(contains(dictionary.complete("MyP", 10), "MyProject"));
    assert(!contains(dictionary.complete("myp", 10), "MyProject"));
    assert(!contains(dictionary.complete("typ", 10), "typo")); // Bad words aren't offered.

    // Legacy text spellfiles can specify their own encoding.
    const auto latin = root / "legacy.add";
    write_bytes(latin, "/encoding=ISO-8859-1\nM\xE4" "dchen\n");
    auto legacy = blink_nuspell::PersonalDictionary::load({latin});
    assert(legacy.accepts("Mädchen"));
    assert(contains(legacy.complete("mäd", 10), "Mädchen"));

    // Missing spellfiles are expected before the user first invokes `zg`.
    auto missing = blink_nuspell::PersonalDictionary::load({root / "not-created.add"});
    assert(missing.size() == 0);

    fs::remove_all(root);
    std::cout << "personal dictionary tests passed\n";
}
