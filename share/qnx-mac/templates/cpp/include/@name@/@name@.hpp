// @name@'s library: running statistics over a series of numbers, kept without storing the numbers.
#pragma once

#include <cstddef>
#include <optional>
#include <string>
#include <string_view>

namespace @name_c@ {

class Stats {
public:
    // Adds a number to the series.
    void add(double x);

    std::size_t count() const { return count_; }
    // The smallest, largest and mean value: none for an empty series.
    std::optional<double> min() const;
    std::optional<double> max() const;
    std::optional<double> mean() const;
    // The sample standard deviation: 0 with fewer than two numbers.
    double stddev() const;
    // "n=3 min=3 max=5 mean=4 sd=1", or "n=0" for an empty series.
    std::string summary() const;

private:
    std::size_t count_ = 0;
    double min_ = 0, max_ = 0, mean_ = 0;
    double m2_ = 0;  // the sum of squared differences from the mean
};

// Reads a whole string as a finite number; none if it isn't one ("", "12abc", "1e999").
std::optional<double> parse(std::string_view text);

}  // namespace @name_c@
