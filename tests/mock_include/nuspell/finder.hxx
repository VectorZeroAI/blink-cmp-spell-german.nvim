#pragma once
#include <filesystem>
#include <vector>

namespace nuspell {
inline void append_default_dir_paths(std::vector<std::filesystem::path>&) {}
inline std::filesystem::path search_dirs_for_one_dict(
    const std::vector<std::filesystem::path>& dirs,
    const std::filesystem::path& stem
) {
    for (const auto& dir : dirs) {
        const auto aff = dir / (stem.string() + ".aff");
        if (std::filesystem::is_regular_file(aff)) return aff;
    }
    return {};
}
} // namespace nuspell
