// Fuzzes Uno through its public C API: a small model (n <= 4 variables, m <= 3 constraints) is built from the
// fuzz bytes (dimensions, bounds, sense, quadratic objective/constraint coefficients, initial point, preset,
// a few options) and solved with an iteration limit.
//   f(x) = 1/2 sum_i q_i (x_i - t_i)^2 ;  c_j(x) = sum_i a_ji x_i + p_j x_0^2
#include <cmath>
#include <cstdint>
#include <cstring>
#include <limits>
#include <vector>
#include "Uno_C_API.h"

namespace {
   struct Problem {
      int n, m;
      double q[4], t[4];
      double a[3][4], p[3];
   };

   struct Reader {
      const uint8_t* data;
      size_t size, position = 0;
      uint8_t byte() { return position < size ? data[position++] : 0; }
      double small() { return (static_cast<int>(byte()) - 128) / 16.; } // [-8, 8)
      // a bound: usually finite, sometimes infinite, sometimes a value the library must reject (NaN)
      double bound(bool lower) {
         const uint8_t b = byte();
         if (b < 16) return lower ? -std::numeric_limits<double>::infinity() : std::numeric_limits<double>::infinity();
         if (b < 20) return lower ? -1e20 : 1e20;
         if (b < 22) return std::numeric_limits<double>::quiet_NaN();
         return (static_cast<int>(b) - 128) / 16.;
      }
   };

   uno_int objective(uno_int n, const double* x, double* value, uno_evaluation_context*, void* user_data) {
      const Problem& problem = *static_cast<Problem*>(user_data);
      double sum = 0.;
      for (int i = 0; i < n; ++i) sum += 0.5*problem.q[i]*(x[i] - problem.t[i])*(x[i] - problem.t[i]);
      *value = sum;
      return 0;
   }

   uno_int gradient(uno_int n, const double* x, double* g, uno_evaluation_context*, void* user_data) {
      const Problem& problem = *static_cast<Problem*>(user_data);
      for (int i = 0; i < n; ++i) g[i] = problem.q[i]*(x[i] - problem.t[i]);
      return 0;
   }

   uno_int constraints(uno_int n, uno_int m, const double* x, double* c, uno_evaluation_context*, void* user_data) {
      const Problem& problem = *static_cast<Problem*>(user_data);
      for (int j = 0; j < m; ++j) {
         double sum = problem.p[j]*x[0]*x[0];
         for (int i = 0; i < n; ++i) sum += problem.a[j][i]*x[i];
         c[j] = sum;
      }
      return 0;
   }

   // dense Jacobian, row-major
   uno_int jacobian(uno_int n, uno_int m, uno_int, const double* x, double* values, uno_evaluation_context*, void* user_data) {
      const Problem& problem = *static_cast<Problem*>(user_data);
      for (int j = 0; j < m; ++j) {
         for (int i = 0; i < n; ++i) values[j*n + i] = problem.a[j][i] + (i == 0 ? 2.*problem.p[j]*x[0] : 0.);
      }
      return 0;
   }

   // lower triangle, diagonal only: (i, i)
   uno_int hessian(uno_int n, uno_int m, uno_int, const double*, double rho, const double* y, double* values,
         uno_evaluation_context*, void* user_data) {
      const Problem& problem = *static_cast<Problem*>(user_data);
      for (int i = 0; i < n; ++i) values[i] = rho*problem.q[i];
      // default sign convention: L = rho f - y^T c
      for (int j = 0; j < m; ++j) values[0] -= y[j]*2.*problem.p[j];
      return 0;
   }
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
   if (size < 8) {
      return -1;
   }
   Reader reader{data, size};
   Problem problem;
   const uint8_t shape = reader.byte();
   problem.n = 1 + shape % 4;
   problem.m = (shape / 4) % 4; // 0..3
   const bool nonlinear = (shape & 0x40) != 0;
   const bool with_hessian = (shape & 0x80) == 0;
   const uint8_t selector = reader.byte();
   static const char* presets[] = {"filtersqp", "ipopt", "funnelsqp", "filterslp", "auto"};
   const char* preset = presets[selector % 5];
   const uno_int sense = (selector & 0x08) ? UNO_MAXIMIZE : UNO_MINIMIZE;
   const bool one_based = false;
   (void) one_based;

   for (int i = 0; i < 4; ++i) {
      problem.q[i] = std::fabs(reader.small()) + 0.1;
      problem.t[i] = reader.small();
   }
   for (int j = 0; j < 3; ++j) {
      problem.p[j] = nonlinear ? reader.small()/4. : 0.;
      for (int i = 0; i < 4; ++i) problem.a[j][i] = reader.small();
   }
   double lower[4], upper[4], x0[4];
   for (int i = 0; i < problem.n; ++i) {
      lower[i] = reader.bound(true);
      upper[i] = reader.bound(false);
      x0[i] = reader.small();
   }
   double c_lower[3], c_upper[3];
   for (int j = 0; j < problem.m; ++j) {
      c_lower[j] = reader.bound(true);
      c_upper[j] = reader.bound(false);
   }

   uno_model* model = nullptr;
   const uno_int type = nonlinear ? UNO_PROBLEM_NONLINEAR : UNO_PROBLEM_QUADRATIC;
   if (uno_create_model(type, problem.n, lower, upper, UNO_ZERO_BASED_INDEXING, &model) != UNO_STATUS_SUCCESS) {
      return 0;
   }
   uno_set_objective(model, sense, objective, gradient);
   uno_set_user_data(model, &problem);
   uno_set_initial_primal_iterate(model, x0);
   if (problem.m > 0) {
      std::vector<uno_int> rows, columns;
      for (int j = 0; j < problem.m; ++j) {
         for (int i = 0; i < problem.n; ++i) {
            rows.push_back(j);
            columns.push_back(i);
         }
      }
      uno_set_constraints(model, problem.m, constraints, c_lower, c_upper, static_cast<uno_int>(rows.size()),
         rows.data(), columns.data(), jacobian);
   }
   if (with_hessian) {
      std::vector<uno_int> indices(static_cast<size_t>(problem.n));
      for (int i = 0; i < problem.n; ++i) indices[static_cast<size_t>(i)] = i;
      uno_set_lagrangian_hessian(model, problem.n, UNO_LOWER_TRIANGLE, indices.data(), indices.data(), hessian);
   }

   uno_solver* solver = nullptr;
   if (uno_create_solver(&solver) == UNO_STATUS_SUCCESS) {
      uno_set_solver_string_option(solver, "logger", "SILENT");
      uno_set_solver_integer_option(solver, "max_iterations", 30);
      uno_set_solver_preset(solver, preset);
      if (uno_optimize(solver, model) == UNO_STATUS_SUCCESS) {
         double primals[4];
         uno_get_primal_solution(solver, problem.n, primals);
      }
      uno_destroy_solver(solver);
   }
   uno_destroy_model(model);
   return 0;
}
