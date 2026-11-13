// @name@'s library: see include/@name@/@name@.hpp.
#include "@name@/@name@.hpp"

#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <sstream>

namespace @name_c@ {

// Welford's method: the mean and the sum of squares move with each number, which stays accurate
// where summing x and x * x would lose precision.
void Stats::add(double x) {
    ++count_;
    if (count_ == 1 || x < min_) min_ = x;
    if (count_ == 1 || x > max_) max_ = x;
    double delta = x - mean_;
    mean_ += delta / static_cast<double>(count_);
    m2_ += delta * (x - mean_);
}

std::optional<double> Stats::min() const { return count_ ? std::optional(min_) : std::nullopt; }
std::optional<double> Stats::max() const { return count_ ? std::optional(max_) : std::nullopt; }
std::optional<double> Stats::mean() const { return count_ ? std::optional(mean_) : std::nullopt; }

double Stats::stddev() const {
    return count_ < 2 ? 0.0 : std::sqrt(m2_ / static_cast<double>(count_ - 1));
}

std::string Stats::summary() const {
    std::ostringstream out;
    out << "n=" << count_;
    if (count_) out << " min=" << min_ << " max=" << max_ << " mean=" << mean_ << " sd=" << stddev();
    return out.str();
}

std::optional<double> parse(std::string_view text) {
    std::string copy(text);  // strtod needs a terminated string
    char *end = nullptr;
    errno = 0;
    double x = std::strtod(copy.c_str(), &end);
    if (copy.empty() || end != copy.c_str() + copy.size() || errno == ERANGE || !std::isfinite(x)) {
        return std::nullopt;
    }
    return x;
}

}  // namespace @name_c@
