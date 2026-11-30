#include "Normalize.h"
#include <algorithm>
#include <chrono>
#include <iostream>
#include <vector>

int main() {
    for (const bool assistant : {false, true}) {
        std::string raw = "{\"type\":\"" + std::string(assistant ? "assistant" : "user") +
            "\",\"uuid\":\"many-tools\",\"message\":{\"id\":\"api\",\"content\":[";
        for (size_t i = 0; i < 10000; ++i) {
            if (i) raw += ',';
            raw += assistant ? "{\"type\":\"tool_use\",\"id\":\"t" + std::to_string(i) + "\",\"name\":\"Read\",\"input\":{}}" :
                "{\"type\":\"tool_result\",\"tool_use_id\":\"t" + std::to_string(i) + "\",\"content\":\"done\"}";
        }
        raw += "]}}";
        simdjson::dom::parser parser; const auto value = parser.parse(raw).value();
        size_t checksum = 0;
        for (size_t i = 0; i < 3; ++i) checksum += tessera::normalize("claude", value, false).json.size();
        std::vector<double> samples;
        for (size_t sample = 0; sample < 9; ++sample) {
            const auto begin = std::chrono::steady_clock::now();
            for (size_t i = 0; i < 20; ++i) checksum += tessera::normalize("claude", value, false).json.size();
            samples.push_back(std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - begin).count() / 20);
        }
        std::sort(samples.begin(), samples.end());
        std::cout << "assistant=" << assistant << " bytes=" << raw.size() << " median_ms=" << samples[4] << " checksum=" << checksum << std::endl;
    }
}
