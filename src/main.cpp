#include "word_index.hpp"
#include "personal_dictionary.hpp"

#include <nuspell/dictionary.hxx>
#include <nuspell/finder.hxx>

#include <algorithm>
#include <charconv>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <filesystem>
#include <iostream>
#include <list>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

namespace fs = std::filesystem;

namespace {

struct Options {
    std::string dictionary = "de_DE";
    std::string aff_path;
    std::vector<fs::path> dictionary_dirs;
    std::vector<fs::path> personal_dictionaries;
    std::size_t max_completions = 24;
    std::size_t max_suggestions = 8;
    std::size_t cache_size = 512;
    std::size_t max_keyword_bytes = 96;
};

struct Hit {
    char kind; // S = Nuspell correction, C = .dic prefix completion
    std::string word;
};

struct CacheEntry {
    std::vector<Hit> hits;
    std::list<std::string>::iterator lru_position;
};

std::size_t parse_size(const std::string& value, const std::string& option) {
    std::size_t parsed_value = 0;
    const char* first = value.data();
    const char* last = first + value.size();
    const auto result = std::from_chars(first, last, parsed_value);
    if (result.ec != std::errc{} || result.ptr != last) {
        throw std::runtime_error("invalid numeric value for " + option + ": " + value);
    }
    return parsed_value;
}

Options parse_args(int argc, char** argv) {
    Options options;
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        auto next = [&]() -> std::string {
            if (i + 1 >= argc) throw std::runtime_error("missing value after " + arg);
            return argv[++i];
        };

        if (arg == "--dictionary") {
            options.dictionary = next();
        } else if (arg == "--aff") {
            options.aff_path = next();
        } else if (arg == "--dictionary-dir") {
            options.dictionary_dirs.emplace_back(next());
        } else if (arg == "--personal-dictionary") {
            options.personal_dictionaries.emplace_back(next());
        } else if (arg == "--max-completions") {
            options.max_completions = parse_size(next(), arg);
        } else if (arg == "--max-suggestions") {
            options.max_suggestions = parse_size(next(), arg);
        } else if (arg == "--cache-size") {
            options.cache_size = parse_size(next(), arg);
        } else if (arg == "--max-keyword-bytes") {
            options.max_keyword_bytes = parse_size(next(), arg);
        } else if (arg == "--help") {
            std::cout
                << "blink-cmp-nuspell helper\n"
                << "  --dictionary STEM       Dictionary stem (default de_DE)\n"
                << "  --aff PATH               Explicit .aff dictionary path\n"
                << "  --dictionary-dir DIR    Additional dictionary search directory (repeatable)\n"
                << "  --personal-dictionary PATH  Neovim/Vim text .add file (repeatable)\n"
                << "  --max-completions N     Prefix results (0..200, default 24)\n"
                << "  --max-suggestions N     Corrections (0..50, default 8)\n"
                << "  --cache-size N          Worker cache entries (0..8192, default 512)\n"
                << "  --max-keyword-bytes N   Input token limit (1..4096, default 96)\n";
            std::exit(0);
        } else {
            throw std::runtime_error("unknown argument: " + arg);
        }
    }

    if (options.dictionary.empty()) throw std::runtime_error("dictionary must not be empty");
    if (options.max_completions > 200) throw std::runtime_error("max-completions must be <= 200");
    if (options.max_suggestions > 50) throw std::runtime_error("max-suggestions must be <= 50");
    if (options.cache_size > 8192) throw std::runtime_error("cache-size must be <= 8192");
    if (options.max_keyword_bytes == 0 || options.max_keyword_bytes > 4096) {
        throw std::runtime_error("max-keyword-bytes must be between 1 and 4096");
    }
    return options;
}

fs::path resolve_dictionary(const Options& options) {
    if (!options.aff_path.empty()) {
        const fs::path path(options.aff_path);
        if (!fs::is_regular_file(path)) {
            throw std::runtime_error("dictionary affix file does not exist: " + path.string());
        }
        if (path.extension() != ".aff") {
            throw std::runtime_error("dictionary_aff must point to a .aff file: " + path.string());
        }
        return path;
    }

    const fs::path dictionary(options.dictionary);
    if (dictionary.has_parent_path() || dictionary.extension() == ".aff") {
        fs::path aff = dictionary;
        if (aff.extension() != ".aff") aff += ".aff";
        if (!fs::is_regular_file(aff)) {
            throw std::runtime_error("dictionary path does not exist: " + aff.string());
        }
        return aff;
    }

    std::vector<fs::path> directories = options.dictionary_dirs;
    nuspell::append_default_dir_paths(directories);
    const fs::path found = nuspell::search_dirs_for_one_dict(directories, dictionary);
    if (found.empty()) {
        throw std::runtime_error(
            "Nuspell could not find dictionary '" + options.dictionary +
            "'. Install its Hunspell .aff/.dic files, add dictionary_dirs, or set dictionary_aff."
        );
    }
    return found;
}

bool has_protocol_control(std::string_view value) {
    return value.find('\t') != std::string_view::npos ||
           value.find('\n') != std::string_view::npos ||
           value.find('\r') != std::string_view::npos ||
           value.find('\0') != std::string_view::npos;
}

std::vector<Hit> query_dictionary(
    nuspell::Dictionary& dictionary,
    const blink_nuspell::WordIndex& index,
    const blink_nuspell::PersonalDictionary& personal,
    const std::string& query,
    const Options& options
) {
    std::vector<Hit> hits;
    hits.reserve(options.max_suggestions + options.max_completions);
    std::unordered_set<std::string> seen;
    seen.reserve(options.max_suggestions + options.max_completions + 4);
    // Correct words do not need a correction search. This is the expensive
    // operation and is deliberately skipped for valid words.
    const bool is_personal_bad = personal.forbids(query);
    const bool is_correct = !is_personal_bad &&
        (personal.accepts(query) || dictionary.spell(query));
    if (options.max_suggestions > 0 && !is_correct) {
        std::vector<std::string> suggestions;
        dictionary.suggest(query, suggestions);

        std::size_t added = 0;
        for (const auto& suggestion : suggestions) {
            if (suggestion.empty() || has_protocol_control(suggestion) ||
                personal.forbids(suggestion) || personal.accepts(suggestion)) continue;
            const auto key = blink_nuspell::WordIndex::fold(suggestion);
            if (suggestion == query || !seen.insert(key).second) continue;
            hits.push_back(Hit{'S', suggestion});
            if (++added >= options.max_suggestions) break;
        }
    }

    if (options.max_completions > 0) {
        // User words rank ahead of base dictionary entries. Both indexes are
        // loaded/reloaded out of the editor's UI thread and never parsed per keystroke.
        const auto scan_limit = std::min<std::size_t>(
            1000, options.max_completions + options.max_suggestions + 32
        );
        std::size_t added = 0;
        for (const auto& word : personal.complete(query, scan_limit)) {
            const auto key = blink_nuspell::WordIndex::fold(word);
            if (!seen.insert(key).second) continue;
            hits.push_back(Hit{'P', word});
            if (++added >= options.max_completions) break;
        }
        if (added < options.max_completions) {
            for (const auto& word : index.complete(query, scan_limit)) {
                if (personal.forbids(word)) continue;
                const auto key = blink_nuspell::WordIndex::fold(word);
                if (!seen.insert(key).second) continue;
                hits.push_back(Hit{'C', word});
                if (++added >= options.max_completions) break;
            }
        }
    }

    return hits;
}

void emit_result(std::uint64_t id, const std::vector<Hit>& hits) {
    for (const auto& hit : hits) {
        if (has_protocol_control(hit.word)) continue;
        std::cout << id << '\t' << hit.kind << '\t' << hit.word << '\n';
    }
    std::cout << id << "\t.\t\n";
    std::cout.flush();
}

void touch_cache(
    std::unordered_map<std::string, CacheEntry>& cache,
    std::list<std::string>& lru,
    const std::string& key,
    std::size_t capacity,
    std::vector<Hit> hits
) {
    if (capacity == 0) return;

    auto found = cache.find(key);
    if (found != cache.end()) {
        found->second.hits = std::move(hits);
        lru.splice(lru.begin(), lru, found->second.lru_position);
        return;
    }

    lru.push_front(key);
    cache.emplace(key, CacheEntry{std::move(hits), lru.begin()});
    while (cache.size() > capacity) {
        cache.erase(lru.back());
        lru.pop_back();
    }
}

} // namespace

int main(int argc, char** argv) {
    try {
        Options options = parse_args(argc, argv);
        const fs::path aff_path = resolve_dictionary(options);

        nuspell::Dictionary dictionary;
        dictionary.load_aff_dic(aff_path);
        const auto word_index = blink_nuspell::WordIndex::load(aff_path);
        auto personal = blink_nuspell::PersonalDictionary::load(options.personal_dictionaries);

        // Signal readiness only after both Nuspell and the completion index are
        // loaded. The editor queues requests while this happens off-thread.
        std::cout << "READY\t1\n" << std::flush;

        std::unordered_map<std::string, CacheEntry> cache;
        std::list<std::string> lru;
        cache.reserve(options.cache_size);

        std::string line;
        while (std::getline(std::cin, line)) {
            // Personal files are ordinary text and can be changed by :zg,
            // :spellgood, or NuspellAddWord while the worker remains alive.
            if (line == "R" || line.rfind("P\t", 0) == 0 || line == "P") {
                if (line == "P" || line.rfind("P\t", 0) == 0) {
                    options.personal_dictionaries.clear();
                    if (line.size() > 2) {
                        std::size_t start = 2;
                        while (start <= line.size()) {
                            const auto end = line.find('\t', start);
                            const auto value = line.substr(
                                start, (end == std::string::npos ? line.size() : end) - start
                            );
                            if (!value.empty()) options.personal_dictionaries.emplace_back(value);
                            if (end == std::string::npos) break;
                            start = end + 1;
                        }
                    }
                }
                personal = blink_nuspell::PersonalDictionary::load(options.personal_dictionaries);
                cache.clear();
                lru.clear();
                std::cout << "RELOADED\n" << std::flush;
                continue;
            }

            if (line.size() > options.max_keyword_bytes + 32) continue;
            const auto separator = line.find('\t');
            if (separator == std::string::npos) continue;

            std::uint64_t id = 0;
            const auto id_text = std::string_view(line.data(), separator);
            const auto parsed = std::from_chars(id_text.data(), id_text.data() + id_text.size(), id);
            if (parsed.ec != std::errc{} || parsed.ptr != id_text.data() + id_text.size()) continue;

            const std::string query = line.substr(separator + 1);
            if (query.empty() || query.size() > options.max_keyword_bytes || has_protocol_control(query)) {
                emit_result(id, {});
                continue;
            }

            const auto cached = cache.find(query);
            if (cached != cache.end()) {
                lru.splice(lru.begin(), lru, cached->second.lru_position);
                emit_result(id, cached->second.hits);
                continue;
            }

            try {
                auto hits = query_dictionary(dictionary, word_index, personal, query, options);
                touch_cache(cache, lru, query, options.cache_size, hits);
                emit_result(id, hits);
            } catch (const std::exception& error) {
                std::cerr << "blink-cmp-nuspell: query failed: " << error.what() << '\n';
                emit_result(id, {});
            }
        }

        return 0;
    } catch (const std::exception& error) {
        std::cerr << "blink-cmp-nuspell: " << error.what() << '\n';
        return 1;
    }
}
