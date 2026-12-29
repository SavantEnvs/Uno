// Fuzzes Uno's option file reader: the fuzz bytes are written to a temp file and loaded with
// Options::load_option_file (tokenizer, quoting, type parsing and validation in Options::set).
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <string>
#include <unistd.h>
#include "options/DefaultOptions.hpp"
#include "options/Options.hpp"

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
   const char* tmp_dir = getenv("TMPDIR");
   std::string path = std::string(tmp_dir ? tmp_dir : "/tmp") + "/uno_opt_XXXXXX";
   const int fd = mkstemp(&path[0]);
   if (fd < 0) {
      return -1;
   }
   size_t written = 0;
   while (written < size) {
      const ssize_t result = write(fd, data + written, size - written);
      if (result <= 0) {
         break;
      }
      written += static_cast<size_t>(result);
   }
   close(fd);

   uno::Options options;
   uno::DefaultOptions::load(options);
   try {
      uno::Options::load_option_file(options, path);
   }
   catch (const std::exception&) {
      // InvalidOptionFile / InvalidArgument / ...: the documented way to reject a malformed file
   }
   unlink(path.c_str());
   return 0;
}
