#include "../src/word_index.hpp"

#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>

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
    const fs::path root = fs::temp_directory_path() / "blink-cmp-nuspell-index-test";
    fs::remove_all(root);
    fs::create_directories(root);

    const auto aff = root / "de_DE.aff";
    const auto dic = root / "de_DE.dic";
    write_bytes(aff, "SET UTF-8\nTRY abcdefghijklmnopqrstuvwxyz\n");
    write_bytes(dic,
        "8\n"
        "Haus/AB\n"
        "Hausboot/AB\tst:n\n"
        "Haustür\n"
        "Straße\n"
        "slash\\/word/X\n"
        "Mädchen\n"
        "/leading\n"
        "Morphword st:lemma\n"
    );

    const auto index = blink_nuspell::WordIndex::load(aff);
    assert(index.size() == 8);
    assert(contains(index.complete("hau", 20), "Haus"));
    assert(contains(index.complete("hau", 20), "Hausboot"));
    assert(contains(index.complete("hau", 20), "Haustür"));
    assert(!contains(index.complete("Haus", 20), "Haus")); // Exact token is not suggested again.
    assert(!contains(index.complete("HAUS", 20), "Haus")); // Case-folded exact token is excluded.
    assert(contains(index.complete("strass", 20), "Straße")); // German sharp-s case folding.
    assert(contains(index.complete("slash/", 20), "slash/word")); // Escaped slash.
    assert(contains(index.complete("/lea", 20), "/leading")); // Leading slash is literal.
    assert(contains(index.complete("morph", 20), "Morphword")); // Space-delimited morphology.
    assert(contains(index.complete("mäd", 20), "Mädchen"));
    assert(blink_nuspell::WordIndex::fold("Straße") == blink_nuspell::WordIndex::fold("Strasse"));

    // Legacy Hunspell encodings are converted using the SET directive.
    const auto latin_aff = root / "de_LA.aff";
    const auto latin_dic = root / "de_LA.dic";
    write_bytes(latin_aff, "SET ISO-8859-1\n");
    std::string latin = "2\nM\xE4" "dchen\nStra\xDF" "e\n";
    write_bytes(latin_dic, latin);
    const auto latin_index = blink_nuspell::WordIndex::load(latin_aff);
    assert(contains(latin_index.complete("mäd", 10), "Mädchen"));
    assert(contains(latin_index.complete("strass", 10), "Straße"));

    // UTF-8 BOM and CRLF support.
    const auto bom_aff = root / "de_BOM.aff";
    const auto bom_dic = root / "de_BOM.dic";
    write_bytes(bom_aff, "SET UTF-8\r\n");
    write_bytes(bom_dic, "\xEF\xBB\xBF" "1\r\nÜber\r\n");
    const auto bom_index = blink_nuspell::WordIndex::load(bom_aff);
    assert(contains(bom_index.complete("ü", 10), "Über"));

    // Empty and count-only dictionaries fail early instead of silently
    // exposing an empty completion source.
    const auto empty_aff = root / "empty.aff";
    const auto empty_dic = root / "empty.dic";
    write_bytes(empty_aff, "SET UTF-8\n");
    write_bytes(empty_dic, "");
    bool empty_rejected = false;
    try {
        (void)blink_nuspell::WordIndex::load(empty_aff);
    } catch (const std::runtime_error&) {
        empty_rejected = true;
    }
    assert(empty_rejected);

    const auto count_aff = root / "count.aff";
    const auto count_dic = root / "count.dic";
    write_bytes(count_aff, "SET UTF-8\n");
    write_bytes(count_dic, "0\n");
    bool count_rejected = false;
    try {
        (void)blink_nuspell::WordIndex::load(count_aff);
    } catch (const std::runtime_error&) {
        count_rejected = true;
    }
    assert(count_rejected);

    fs::remove_all(root);
    std::cout << "word_index tests passed\n";
}
