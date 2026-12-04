package client

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/url"
	"strings"

	"github.com/AFK-surf/comma/systems/cli/bft/internal/output"
)

// maxResponseBytes bounds one response body read into memory. The largest
// expected body is a billing usage export, which the server caps by rows.
const maxResponseBytes = 64 << 20

// Response is one API answer read by Request.
//
// A JSON answer sets Data: the `data` member of a `{"ok": true}` envelope,
// or the whole document for an endpoint that answers bare JSON. A non-JSON
// answer (for example text/csv) sets Raw and leaves Data nil. An empty
// answer, such as HTTP 204, sets neither.
type Response struct {
	Status      int
	ContentType string
	Header      http.Header
	Data        any
	Raw         []byte
}

// JSON reports whether the response carried a JSON document.
func (r Response) JSON() bool {
	return r.Data != nil
}

// Request sends one authenticated request with any supported method.
// The body is JSON-encoded unless it is a json.RawMessage, which is sent as is.
func (c Client) Request(ctx context.Context, method, path string, query url.Values, body any) (Response, output.Error) {
	method = strings.ToUpper(strings.TrimSpace(method))
	switch method {
	case http.MethodGet, http.MethodPost, http.MethodPut, http.MethodPatch, http.MethodDelete:
	default:
		return Response{}, output.Usage("invalid_http_method", "Use GET, POST, PUT, PATCH, or DELETE.", map[string]any{"method": method})
	}
	if strings.TrimSpace(c.BaseURL) == "" {
		return Response{}, output.Usage("missing_api_base_url", "Set BFT_URL, pass --url, or choose an environment with --env prod|staging|local.", nil)
	}
	if strings.TrimSpace(c.Token) == "" {
		return Response{}, output.Usage("missing_api_token", "Run bft auth login first.", nil)
	}

	endpoint, err := url.Parse(c.BaseURL + path)
	if err != nil {
		return Response{}, output.Error{ExitCode: output.ExitUsage, Code: "invalid_api_base_url", Message: "BFT API URL is invalid.", Details: map[string]any{"reason": err.Error()}}
	}
	values := endpoint.Query()
	for key, items := range query {
		for _, item := range items {
			values.Add(key, item)
		}
	}
	endpoint.RawQuery = values.Encode()

	var reader io.Reader
	if body != nil {
		var encoded []byte
		if raw, ok := body.(json.RawMessage); ok {
			encoded = raw
		} else {
			encoded, err = json.Marshal(body)
			if err != nil {
				return Response{}, output.Error{ExitCode: output.ExitSoftware, Code: "json_encode_failed", Message: "Could not encode API request.", Details: map[string]any{"reason": err.Error()}}
			}
		}
		reader = bytes.NewReader(encoded)
	}

	req, err := http.NewRequestWithContext(ctx, method, endpoint.String(), reader)
	if err != nil {
		return Response{}, output.Error{ExitCode: output.ExitSoftware, Code: "api_request_failed", Message: "Could not build BFT API request.", Details: map[string]any{"reason": err.Error()}}
	}
	req.Header.Set("Accept", "application/json, text/csv;q=0.9, */*;q=0.1")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Authorization", "Bearer "+c.Token)

	httpClient := c.HTTPClient
	if httpClient == nil {
		httpClient = http.DefaultClient
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		return Response{}, output.Error{ExitCode: output.ExitUnavailable, Code: "api_unavailable", Message: "Could not reach the BFT API.", Details: map[string]any{"reason": err.Error()}, Retryable: true}
	}
	defer resp.Body.Close()

	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes+1))
	if err != nil {
		return Response{}, output.Error{ExitCode: output.ExitUnavailable, Code: "api_read_failed", Message: "Could not read the BFT API response.", Details: map[string]any{"http_status": resp.StatusCode, "reason": err.Error()}, Retryable: true}
	}
	if len(raw) > maxResponseBytes {
		return Response{}, output.Error{ExitCode: output.ExitUnavailable, Code: "api_response_too_large", Message: "The BFT API response is larger than the CLI reads.", Details: map[string]any{"http_status": resp.StatusCode, "max_bytes": maxResponseBytes}}
	}
	return decodeResponse(resp, raw)
}

func decodeResponse(resp *http.Response, raw []byte) (Response, output.Error) {
	result := Response{Status: resp.StatusCode, ContentType: resp.Header.Get("Content-Type"), Header: resp.Header}
	success := resp.StatusCode >= 200 && resp.StatusCode < 300
	trimmed := bytes.TrimSpace(raw)

	if len(trimmed) == 0 {
		if success {
			return result, output.Error{}
		}
		return Response{}, statusError(resp.StatusCode, "", "", nil)
	}

	if !isJSONContent(result.ContentType, trimmed) {
		if success {
			result.Raw = raw
			return result, output.Error{}
		}
		return Response{}, statusError(resp.StatusCode, "", "", map[string]any{"body": snippet(trimmed)})
	}

	var document any
	if err := json.Unmarshal(trimmed, &document); err != nil {
		if success {
			result.Raw = raw
			return result, output.Error{}
		}
		return Response{}, statusError(resp.StatusCode, "", "", map[string]any{"body": snippet(trimmed)})
	}

	envelope, isObject := document.(map[string]any)
	if isObject {
		if ok, hasOK := envelope["ok"].(bool); hasOK {
			if ok {
				data := envelope["data"]
				if data == nil {
					data = map[string]any{}
				}
				result.Data = data
				return result, output.Error{}
			}
			code, message, details := envelopeError(envelope["error"])
			return Response{}, statusError(resp.StatusCode, code, message, details)
		}
	}

	if success {
		result.Data = document
		return result, output.Error{}
	}
	// A bare JSON error, such as {"error": "forbidden"} or
	// {"error": "invalid_filter", "field": "from"}.
	if isObject {
		code, message, details := envelopeError(envelope["error"])
		if details == nil {
			details = map[string]any{}
		}
		for key, value := range envelope {
			if key != "error" {
				details[key] = value
			}
		}
		return Response{}, statusError(resp.StatusCode, code, message, details)
	}
	return Response{}, statusError(resp.StatusCode, "", "", nil)
}

func envelopeError(value any) (string, string, map[string]any) {
	switch apiErr := value.(type) {
	case map[string]any:
		code, _ := apiErr["code"].(string)
		message, _ := apiErr["message"].(string)
		details, _ := apiErr["details"].(map[string]any)
		if details == nil {
			details = map[string]any{}
		}
		return code, message, details
	case string:
		return apiErr, "", map[string]any{}
	default:
		return "", "", nil
	}
}

func statusError(status int, code, message string, details map[string]any) output.Error {
	if code == "" {
		code = fmt.Sprintf("http_%d", status)
	}
	if message == "" {
		message = fmt.Sprintf("BFT API request failed with HTTP %d (%s).", status, code)
	}
	if details == nil {
		details = map[string]any{}
	}
	if redacted, ok := output.Redact(details).(map[string]any); ok {
		details = redacted
	}
	details["http_status"] = status
	return output.Error{
		ExitCode:   exitForStatus(status, code),
		Code:       code,
		Message:    message,
		Details:    details,
		NextAction: message,
		Retryable:  status >= 500,
	}
}

func isJSONContent(contentType string, body []byte) bool {
	if contentType != "" {
		mediaType, _, err := mime.ParseMediaType(contentType)
		if err == nil {
			return mediaType == "application/json" || strings.HasSuffix(mediaType, "+json")
		}
	}
	return len(body) > 0 && (body[0] == '{' || body[0] == '[')
}

func snippet(body []byte) string {
	const max = 300
	text := strings.TrimSpace(string(body))
	if len(text) > max {
		text = text[:max] + "..."
	}
	return text
}
