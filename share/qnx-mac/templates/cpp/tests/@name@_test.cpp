// The test of @name@'s library, run on QNX by ctest (through qnx-mac run). It prints one "ok" or
// "not ok" line per check and exits with the number of failures.
//
//   qnx-mac run build/@name@_test
#include <cmath>
#include <iostream>
#include <string>

#include "@name@/@name@.hpp"

namespace {

int failures = 0;

void check(bool ok, const std::string &what) {
    std::cout << (ok ? "ok" : "not ok") << " - " << what << '\n';
    if (!ok) ++failures;
}

bool near(std::optional<double> a, double b) { return a && std::fabs(*a - b) < 1e-9; }

}  // namespace

int main() {
    @name_c@::Stats s;
    check(s.count() == 0 && !s.mean() && !s.min() && s.stddev() == 0.0, "an empty series has no mean");
    check(s.summary() == "n=0", "an empty series' summary");

    s.add(4.0);
    check(s.count() == 1 && near(s.min(), 4) && near(s.max(), 4) && near(s.mean(), 4), "one number");

    for (double x : {2.0, 4.0, 4.0, 5.0, 5.0, 7.0, 9.0}) s.add(x);
    check(s.count() == 8 && near(s.min(), 2) && near(s.max(), 9), "count, min and max");
    check(near(s.mean(), 5), "the mean");
    check(near(s.stddev(), std::sqrt(32.0 / 7.0)), "the sample standard deviation");

    @name_c@::Stats three;
    for (double x : {3.0, 4.0, 5.0}) three.add(x);
    check(three.summary() == "n=3 min=3 max=5 mean=4 sd=1", "the summary: " + three.summary());

    check(near(@name_c@::parse("-2.5"), -2.5) && near(@name_c@::parse("1e3"), 1000), "numbers parse");
    check(!@name_c@::parse("") && !@name_c@::parse("12abc") && !@name_c@::parse("1e999") && !@name_c@::parse("nan"),
          "what isn't a finite number doesn't");

    std::cout << "@name@_test: " << failures << (failures == 1 ? " failure" : " failures") << '\n';
    return failures;
}
