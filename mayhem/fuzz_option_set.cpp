// Fuzzes Uno's option-string entry points: Options::set (type detection, conversion, validation),
// the typed getters, tokenize_option_line, get_command_line_options and Presets::set.
// Input: the lines of the input; line 0 is a preset name, the others are "name=value" arguments / option lines.
#include <cstdint>
#include <exception>
#include <string>
#include <vector>
#include "options/DefaultOptions.hpp"
#include "options/Options.hpp"
#include "options/Presets.hpp"

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
   const std::string input(reinterpret_cast<const char*>(data), size);
   std::vector<std::string> lines;
   size_t start = 0;
   while (start <= input.size()) {
      const size_t end = input.find('\n', start);
      if (end == std::string::npos) {
         lines.push_back(input.substr(start));
         break;
      }
      lines.push_back(input.substr(start, end - start));
      start = end + 1;
   }

   uno::Options options;
   uno::DefaultOptions::load(options);
   try {
      uno::Presets::set(options, lines[0]);
   }
   catch (const std::exception&) {
   }

   // command-line style arguments
   std::vector<std::string> storage(lines.begin() + 1, lines.end());
   std::vector<char*> argv;
   argv.push_back(const_cast<char*>("uno"));
   for (std::string& line: storage) {
      argv.push_back(&line[0]);
   }
   try {
      const auto arguments = uno::Options::get_command_line_options(static_cast<int>(argv.size()), argv.data(), 1);
      for (const auto& [name, value]: arguments) {
         try {
            options.set(name, value);
            (void) options.contains(name);
            (void) uno::Options::get_possible_values(name);
            switch (uno::Options::get_option_type(name)) {
               case uno::OptionType::INTEGER: (void) options.get_int_optional(name); break;
               case uno::OptionType::DOUBLE: (void) options.get_double_optional(name); break;
               case uno::OptionType::BOOL: (void) options.get_bool_optional(name); break;
               default: (void) options.get_string_optional(name); break;
            }
         }
         catch (const std::exception&) {
         }
         (void) uno::Options::renamed_option_hint(name);
      }
   }
   catch (const std::exception&) {
   }

   // each line also as an option-file line
   for (const std::string& line: lines) {
      (void) uno::Options::tokenize_option_line(line);
   }
   return 0;
}
