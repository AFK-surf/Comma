#pragma once

#include <cmath>
#include <cstdint>
#include <iomanip>
#include <limits>
#include <map>
#include <optional>
#include <sstream>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

namespace comma::qcc {

struct JsonValue;
using JsonArray = std::vector<JsonValue>;
using JsonObject = std::map<std::string, JsonValue>;

struct JsonValue {
  using Storage = std::variant<std::nullptr_t, bool, int64_t, double, std::string, JsonArray, JsonObject>;
  Storage data = nullptr;

  JsonValue() = default;
  JsonValue(std::nullptr_t) : data(nullptr) {}
  JsonValue(bool b) : data(b) {}
  JsonValue(int v) : data(static_cast<int64_t>(v)) {}
  JsonValue(int64_t v) : data(v) {}
  JsonValue(uint64_t v) : data(static_cast<int64_t>(v)) {}
  JsonValue(double v) : data(v) {}
  JsonValue(const char* s) : data(std::string(s ? s : "")) {}
  JsonValue(std::string s) : data(std::move(s)) {}
  JsonValue(std::string_view s) : data(std::string(s)) {}
  JsonValue(JsonArray a) : data(std::move(a)) {}
  JsonValue(JsonObject o) : data(std::move(o)) {}

  bool is_null() const { return std::holds_alternative<std::nullptr_t>(data); }
  bool is_bool() const { return std::holds_alternative<bool>(data); }
  bool is_int() const { return std::holds_alternative<int64_t>(data); }
  bool is_double() const { return std::holds_alternative<double>(data); }
  bool is_number() const { return is_int() || is_double(); }
  bool is_string() const { return std::holds_alternative<std::string>(data); }
  bool is_array() const { return std::holds_alternative<JsonArray>(data); }
  bool is_object() const { return std::holds_alternative<JsonObject>(data); }

  std::optional<bool> as_bool() const {
    if (auto* p = std::get_if<bool>(&data)) return *p;
    return std::nullopt;
  }

  std::optional<int64_t> as_strict_int() const {
    if (auto* p = std::get_if<int64_t>(&data)) return *p;
    if (auto* d = std::get_if<double>(&data)) {
      if (!std::isfinite(*d)) return std::nullopt;
      if (std::floor(*d) != *d) return std::nullopt;
      if (*d < static_cast<double>(std::numeric_limits<int64_t>::min()) ||
          *d >= static_cast<double>(std::numeric_limits<int64_t>::max())) {
        return std::nullopt;
      }
      return static_cast<int64_t>(*d);
    }
    return std::nullopt;
  }

  std::optional<double> as_finite_double() const {
    if (auto* p = std::get_if<int64_t>(&data)) return static_cast<double>(*p);
    if (auto* d = std::get_if<double>(&data)) {
      if (std::isfinite(*d)) return *d;
    }
    return std::nullopt;
  }

  std::optional<std::string> as_string() const {
    if (auto* p = std::get_if<std::string>(&data)) return *p;
    return std::nullopt;
  }

  const JsonArray* as_array() const { return std::get_if<JsonArray>(&data); }
  const JsonObject* as_object() const { return std::get_if<JsonObject>(&data); }

  const JsonValue* get(const std::string& key) const {
    auto* obj = as_object();
    if (!obj) return nullptr;
    auto it = obj->find(key);
    return it == obj->end() ? nullptr : &it->second;
  }
};

namespace detail {

class JsonParser {
 public:
  explicit JsonParser(std::string_view input) : s_(input) {}

  std::optional<JsonValue> parse() {
    skip_ws();
    auto val = parse_value(0);
    if (!val) return std::nullopt;
    skip_ws();
    if (pos_ != s_.size()) return std::nullopt;
    return val;
  }

 private:
  static constexpr int kMaxDepth = 64;
  std::string_view s_;
  size_t pos_ = 0;

  void skip_ws() {
    while (pos_ < s_.size()) {
      char c = s_[pos_];
      if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
        ++pos_;
      } else {
        break;
      }
    }
  }

  std::optional<JsonValue> parse_value(int depth) {
    if (depth > kMaxDepth) return std::nullopt;
    skip_ws();
    if (pos_ >= s_.size()) return std::nullopt;
    char c = s_[pos_];
    if (c == '{') {
      // Enforce depth limit before entering container (including empty `{}`).
      if (depth + 1 > kMaxDepth) return std::nullopt;
      return parse_object(depth + 1);
    }
    if (c == '[') {
      // Enforce depth limit before entering container (including empty `[]`).
      if (depth + 1 > kMaxDepth) return std::nullopt;
      return parse_array(depth + 1);
    }
    if (c == '"') {
      auto str = parse_string();
      if (!str) return std::nullopt;
      return JsonValue(std::move(*str));
    }
    if (c == 't') return parse_literal("true", JsonValue(true));
    if (c == 'f') return parse_literal("false", JsonValue(false));
    if (c == 'n') return parse_literal("null", JsonValue(nullptr));
    if (c == '-' || (c >= '0' && c <= '9')) return parse_number();
    return std::nullopt;
  }

  std::optional<JsonValue> parse_literal(std::string_view lit, JsonValue val) {
    if (s_.substr(pos_, lit.size()) != lit) return std::nullopt;
    pos_ += lit.size();
    return val;
  }

  static void append_utf8(std::string& out, uint32_t cp) {
    if (cp <= 0x7F) {
      out.push_back(static_cast<char>(cp));
    } else if (cp <= 0x7FF) {
      out.push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
      out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
      out.push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
      out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0x10FFFF) {
      out.push_back(static_cast<char>(0xF0 | ((cp >> 18) & 0x07)));
      out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
  }

  std::optional<uint32_t> parse_hex4() {
    if (pos_ + 4 > s_.size()) return std::nullopt;
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i) {
      char c = s_[pos_++];
      v <<= 4;
      if (c >= '0' && c <= '9') v |= static_cast<uint32_t>(c - '0');
      else if (c >= 'a' && c <= 'f') v |= static_cast<uint32_t>(10 + c - 'a');
      else if (c >= 'A' && c <= 'F') v |= static_cast<uint32_t>(10 + c - 'A');
      else return std::nullopt;
    }
    return v;
  }

  std::optional<std::string> parse_string() {
    if (pos_ >= s_.size() || s_[pos_] != '"') return std::nullopt;
    ++pos_;
    std::string out;
    while (pos_ < s_.size()) {
      unsigned char c = static_cast<unsigned char>(s_[pos_++]);
      if (c == '"') return out;
      if (c < 0x20) return std::nullopt;
      if (c == '\\') {
        if (pos_ >= s_.size()) return std::nullopt;
        char esc = s_[pos_++];
        switch (esc) {
          case '"': out.push_back('"'); break;
          case '\\': out.push_back('\\'); break;
          case '/': out.push_back('/'); break;
          case 'b': out.push_back('\b'); break;
          case 'f': out.push_back('\f'); break;
          case 'n': out.push_back('\n'); break;
          case 'r': out.push_back('\r'); break;
          case 't': out.push_back('\t'); break;
          case 'u': {
            auto cp = parse_hex4();
            if (!cp) return std::nullopt;
            if (*cp >= 0xD800 && *cp <= 0xDBFF) {
              if (pos_ + 2 > s_.size() || s_[pos_] != '\\' || s_[pos_ + 1] != 'u') return std::nullopt;
              pos_ += 2;
              auto low = parse_hex4();
              if (!low || *low < 0xDC00 || *low > 0xDFFF) return std::nullopt;
              uint32_t combined = 0x10000 + (((*cp - 0xD800) << 10) | (*low - 0xDC00));
              append_utf8(out, combined);
            } else if (*cp >= 0xDC00 && *cp <= 0xDFFF) {
              return std::nullopt;
            } else {
              append_utf8(out, *cp);
            }
            break;
          }
          default: return std::nullopt;
        }
      } else {
        out.push_back(static_cast<char>(c));
      }
    }
    return std::nullopt;
  }

  std::optional<JsonValue> parse_number() {
    size_t start = pos_;
    bool is_float = false;
    if (s_[pos_] == '-') ++pos_;
    if (pos_ >= s_.size()) return std::nullopt;
    if (s_[pos_] == '0') {
      ++pos_;
    } else if (s_[pos_] >= '1' && s_[pos_] <= '9') {
      while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
    } else {
      return std::nullopt;
    }
    if (pos_ < s_.size() && s_[pos_] == '.') {
      is_float = true;
      ++pos_;
      if (pos_ >= s_.size() || s_[pos_] < '0' || s_[pos_] > '9') return std::nullopt;
      while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
    }
    if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
      is_float = true;
      ++pos_;
      if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) ++pos_;
      if (pos_ >= s_.size() || s_[pos_] < '0' || s_[pos_] > '9') return std::nullopt;
      while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
    }
    std::string token(s_.substr(start, pos_ - start));
    if (!is_float) {
      try {
        size_t idx = 0;
        long long v = std::stoll(token, &idx, 10);
        if (idx == token.size()) return JsonValue(static_cast<int64_t>(v));
      } catch (...) {
        // Fall through to double parsing for very large numbers.
      }
    }
    try {
      size_t idx = 0;
      double d = std::stod(token, &idx);
      if (idx != token.size() || !std::isfinite(d)) return std::nullopt;
      return JsonValue(d);
    } catch (...) {
      return std::nullopt;
    }
  }

  std::optional<JsonValue> parse_array(int depth) {
    ++pos_;  // '['
    JsonArray arr;
    skip_ws();
    if (pos_ < s_.size() && s_[pos_] == ']') {
      ++pos_;
      return JsonValue(std::move(arr));
    }
    while (pos_ < s_.size()) {
      auto elem = parse_value(depth);
      if (!elem) return std::nullopt;
      arr.push_back(std::move(*elem));
      skip_ws();
      if (pos_ >= s_.size()) return std::nullopt;
      if (s_[pos_] == ']') {
        ++pos_;
        return JsonValue(std::move(arr));
      }
      if (s_[pos_] != ',') return std::nullopt;
      ++pos_;
    }
    return std::nullopt;
  }

  std::optional<JsonValue> parse_object(int depth) {
    ++pos_;  // '{'
    JsonObject obj;
    skip_ws();
    if (pos_ < s_.size() && s_[pos_] == '}') {
      ++pos_;
      return JsonValue(std::move(obj));
    }
    while (pos_ < s_.size()) {
      skip_ws();
      auto key = parse_string();
      if (!key) return std::nullopt;
      skip_ws();
      if (pos_ >= s_.size() || s_[pos_] != ':') return std::nullopt;
      ++pos_;
      auto val = parse_value(depth);
      if (!val) return std::nullopt;
      obj[std::move(*key)] = std::move(*val);
      skip_ws();
      if (pos_ >= s_.size()) return std::nullopt;
      if (s_[pos_] == '}') {
        ++pos_;
        return JsonValue(std::move(obj));
      }
      if (s_[pos_] != ',') return std::nullopt;
      ++pos_;
    }
    return std::nullopt;
  }
};

inline void serialize_string(std::string& out, std::string_view s) {
  out.push_back('"');
  for (unsigned char c : s) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\b': out += "\\b"; break;
      case '\f': out += "\\f"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          static const char hex[] = "0123456789abcdef";
          out += "\\u00";
          out.push_back(hex[(c >> 4) & 0xF]);
          out.push_back(hex[c & 0xF]);
        } else {
          out.push_back(static_cast<char>(c));
        }
    }
  }
  out.push_back('"');
}

inline void serialize_value(std::string& out, const JsonValue& v) {
  if (v.is_null()) {
    out += "null";
  } else if (auto* b = std::get_if<bool>(&v.data)) {
    out += (*b ? "true" : "false");
  } else if (auto* i = std::get_if<int64_t>(&v.data)) {
    out += std::to_string(*i);
  } else if (auto* d = std::get_if<double>(&v.data)) {
    if (!std::isfinite(*d)) {
      out += "null";
    } else {
      std::ostringstream oss;
      oss << std::setprecision(15) << *d;
      out += oss.str();
    }
  } else if (auto* s = std::get_if<std::string>(&v.data)) {
    serialize_string(out, *s);
  } else if (auto* a = std::get_if<JsonArray>(&v.data)) {
    out.push_back('[');
    for (size_t idx = 0; idx < a->size(); ++idx) {
      if (idx > 0) out.push_back(',');
      serialize_value(out, (*a)[idx]);
    }
    out.push_back(']');
  } else if (auto* o = std::get_if<JsonObject>(&v.data)) {
    out.push_back('{');
    bool first = true;
    for (const auto& [k, val] : *o) {
      if (!first) out.push_back(',');
      first = false;
      serialize_string(out, k);
      out.push_back(':');
      serialize_value(out, val);
    }
    out.push_back('}');
  }
}

}  // namespace detail

inline std::optional<JsonValue> json_parse(std::string_view input) {
  return detail::JsonParser(input).parse();
}

inline std::string json_stringify(const JsonValue& value) {
  std::string out;
  out.reserve(128);
  detail::serialize_value(out, value);
  return out;
}

}  // namespace comma::qcc
