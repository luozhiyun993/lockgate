package main

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const testToken = "test-token-0123456789"

const deviceA = "11111111-aaaa-4aaa-8aaa-111111111111"
const deviceB = "22222222-bbbb-4bbb-8bbb-222222222222"

func newTestServer(t *testing.T, dir string) *httptest.Server {
	t.Helper()
	data, err := openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(newAPI(data, testToken).handler())
	t.Cleanup(server.Close)
	return server
}

func call(t *testing.T, server *httptest.Server, method, path, token, body string) (int, []byte) {
	t.Helper()
	request, err := http.NewRequest(method, server.URL+path, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	// 不让客户端自动协商 gzip：这样平时走的是不压缩的回应，压缩的回应由专门的测试覆盖。
	response, err := plainClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	data, _ := io.ReadAll(response.Body)
	return response.StatusCode, data
}

var plainClient = &http.Client{Transport: &http.Transport{DisableCompression: true}}

func dayBody(name, date, hash string, rows ...string) string {
	return `{"name":"` + name + `","days":{"` + date + `":{"hash":"` + hash + `","rows":[` + strings.Join(rows, ",") + `]}}}`
}

const rowOpus = `{"agent":"claudeCode","model":"claude-opus-5-5","project":"","input":10,"output":20,"cacheRead":30,"cacheWrite":4,"cacheWriteLong":1,"cost":0.5}`
const rowCodex = `{"agent":"codex","model":"gpt-6.2-sol","input":7,"output":1,"extra":"kept"}`

type usageReply struct {
	Devices []struct {
		ID      string                       `json:"id"`
		Name    string                       `json:"name"`
		Updated int64                        `json:"updated"`
		Days    map[string][]json.RawMessage `json:"days"`
	} `json:"devices"`
}

func usage(t *testing.T, server *httptest.Server, query string) usageReply {
	t.Helper()
	status, data := call(t, server, "GET", "/v1/usage"+query, testToken, "")
	if status != http.StatusOK {
		t.Fatalf("usage status %d: %s", status, data)
	}
	var reply usageReply
	if err := json.Unmarshal(data, &reply); err != nil {
		t.Fatal(err)
	}
	return reply
}

func TestEveryRouteRequiresTheToken(t *testing.T) {
	server := newTestServer(t, t.TempDir())
	for _, route := range [][2]string{
		{"GET", "/v1/ping"}, {"GET", "/v1/usage"}, {"GET", "/v1/devices/" + deviceA},
		{"PUT", "/v1/devices/" + deviceA}, {"DELETE", "/v1/devices/" + deviceA},
	} {
		for _, token := range []string{"", "wrong-token-0123456789", testToken + "x"} {
			if status, _ := call(t, server, route[0], route[1], token, "{}"); status != http.StatusUnauthorized {
				t.Errorf("%s %s with token %q: status %d, want 401", route[0], route[1], token, status)
			}
		}
	}
	if status, body := call(t, server, "GET", "/v1/ping", testToken, ""); status != http.StatusOK || !strings.Contains(string(body), `"lockgate-usage"`) {
		t.Errorf("ping: status %d body %s", status, body)
	}
	// 不存在的路径同样先要求令牌，不透露有哪些路径。
	if status, _ := call(t, server, "GET", "/v1/nothing-here", "", ""); status != http.StatusUnauthorized {
		t.Errorf("unknown route without token: status %d", status)
	}
	for header, want := range map[string]int{
		"bearer " + testToken: http.StatusOK, // 方案名不区分大小写
		"Basic " + testToken:  http.StatusUnauthorized,
		testToken:             http.StatusUnauthorized,
		"Bearer":              http.StatusUnauthorized,
	} {
		request, _ := http.NewRequest("GET", server.URL+"/v1/ping", nil)
		request.Header.Set("Authorization", header)
		response, err := plainClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != want {
			t.Errorf("Authorization %q: status %d, want %d", header, response.StatusCode, want)
		}
		if want == http.StatusUnauthorized && response.Header.Get("WWW-Authenticate") != "Bearer" {
			t.Errorf("Authorization %q: missing WWW-Authenticate", header)
		}
	}
}

func TestUploadReplacesOnlyTheDaysSent(t *testing.T) {
	server := newTestServer(t, t.TempDir())
	if status, body := call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A", "2026-12-15", "h1", rowOpus)); status != http.StatusOK || !strings.Contains(string(body), `"stored":1`) {
		t.Fatalf("first upload: %d %s", status, body)
	}
	if status, body := call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A", "2026-12-16", "h2", rowOpus, rowCodex)); status != http.StatusOK || !strings.Contains(string(body), `"stored":2`) {
		t.Fatalf("second upload: %d %s", status, body)
	}
	// 再次上传同一天：整天替换，另一天不受影响。
	call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A renamed", "2026-12-16", "h3", rowCodex))
	call(t, server, "PUT", "/v1/devices/"+deviceB, testToken, dayBody("Mac B", "2026-12-16", "h9", rowOpus))

	reply := usage(t, server, "")
	if len(reply.Devices) != 2 || reply.Devices[0].Name != "Mac A renamed" || reply.Devices[1].Name != "Mac B" {
		t.Fatalf("devices: %+v", reply.Devices)
	}
	a := reply.Devices[0]
	if len(a.Days["2026-12-15"]) != 1 || len(a.Days["2026-12-16"]) != 1 || a.Updated == 0 {
		t.Fatalf("device A days: %+v", a)
	}
	// 服务端不认识的字段原样保留。
	if !strings.Contains(string(a.Days["2026-12-16"][0]), `"extra":"kept"`) {
		t.Errorf("row was not kept verbatim: %s", a.Days["2026-12-16"][0])
	}

	status, body := call(t, server, "GET", "/v1/devices/"+deviceA, testToken, "")
	var state struct {
		Name string            `json:"name"`
		Days map[string]string `json:"days"`
	}
	if err := json.Unmarshal(body, &state); err != nil || status != http.StatusOK {
		t.Fatalf("state: %d %s", status, body)
	}
	if state.Name != "Mac A renamed" || state.Days["2026-12-15"] != "h1" || state.Days["2026-12-16"] != "h3" {
		t.Errorf("state: %+v", state)
	}
	// 没见过的机器：空状态，不是错误。
	if status, body := call(t, server, "GET", "/v1/devices/33333333-cccc", testToken, ""); status != http.StatusOK || strings.TrimSpace(string(body)) != `{"days":{}}` {
		t.Errorf("unknown device: %d %s", status, body)
	}
}

func TestSinceFiltersDaysButKeepsDevices(t *testing.T) {
	server := newTestServer(t, t.TempDir())
	call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A", "2026-11-30", "h1", rowOpus))
	call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A", "2026-12-01", "h2", rowOpus))
	reply := usage(t, server, "?since=2026-12-01")
	if len(reply.Devices) != 1 || len(reply.Devices[0].Days) != 1 || reply.Devices[0].Days["2026-12-01"] == nil {
		t.Fatalf("since: %+v", reply.Devices)
	}
	reply = usage(t, server, "?since=2027-01-01")
	if len(reply.Devices) != 1 || len(reply.Devices[0].Days) != 0 {
		t.Fatalf("since after everything: %+v", reply.Devices)
	}
	if status, _ := call(t, server, "GET", "/v1/usage?since=yesterday", testToken, ""); status != http.StatusBadRequest {
		t.Errorf("bad since: status %d", status)
	}
}

func TestDataSurvivesRestartAndDelete(t *testing.T) {
	dir := t.TempDir()
	first := newTestServer(t, dir)
	call(t, first, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A", "2026-12-16", "h1", rowOpus))
	call(t, first, "PUT", "/v1/devices/"+deviceB, testToken, dayBody("Mac B", "2026-12-16", "h2", rowCodex))
	info, err := os.Stat(filepath.Join(dir, deviceA+".json"))
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("device file: %v %v", info, err)
	}

	second := newTestServer(t, dir)
	if reply := usage(t, second, ""); len(reply.Devices) != 2 || len(reply.Devices[0].Days["2026-12-16"]) != 1 {
		t.Fatalf("after restart: %+v", reply.Devices)
	}
	if status, _ := call(t, second, "DELETE", "/v1/devices/"+deviceA, testToken, ""); status != http.StatusNoContent {
		t.Fatalf("delete status %d", status)
	}
	// 重复删除不报错。
	if status, _ := call(t, second, "DELETE", "/v1/devices/"+deviceA, testToken, ""); status != http.StatusNoContent {
		t.Fatalf("second delete status %d", status)
	}
	third := newTestServer(t, dir)
	if reply := usage(t, third, ""); len(reply.Devices) != 1 || reply.Devices[0].ID != deviceB {
		t.Fatalf("after delete and restart: %+v", reply.Devices)
	}
}

func TestInvalidUploadsAreRejectedWithoutChangingData(t *testing.T) {
	server := newTestServer(t, t.TempDir())
	call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A", "2026-12-16", "h1", rowOpus))
	cases := map[string]string{
		"not json":       `{"name":`,
		"missing name":   dayBody("", "2026-12-16", "h", rowOpus),
		"long name":      dayBody(strings.Repeat("名", maxNameLength+1), "2026-12-16", "h", rowOpus),
		"bad date":       dayBody("Mac A", "2026-13-40", "h", rowOpus),
		"date format":    dayBody("Mac A", "20261216", "h", rowOpus),
		"missing hash":   dayBody("Mac A", "2026-12-16", "", rowOpus),
		"row not object": dayBody("Mac A", "2026-12-16", "h", `"text"`),
		"row no model":   dayBody("Mac A", "2026-12-16", "h", `{"agent":"codex"}`),
		"negative count": dayBody("Mac A", "2026-12-16", "h", `{"agent":"codex","model":"m","input":-1}`),
		"count type":     dayBody("Mac A", "2026-12-16", "h", `{"agent":"codex","model":"m","input":"7"}`),
		"negative cost":  dayBody("Mac A", "2026-12-16", "h", `{"agent":"codex","model":"m","cost":-0.1}`),
		"row is null":    dayBody("Mac A", "2026-12-16", "h", `null`),
		"blank agent":    dayBody("Mac A", "2026-12-16", "h", `{"agent":"  ","model":"m"}`),
		"key case":       dayBody("Mac A", "2026-12-16", "h", `{"AGENT":"codex","model":"m"}`),
		"rows not array": `{"name":"Mac A","days":{"2026-12-16":{"hash":"h","rows":{}}}}`,
		"days not map":   `{"name":"Mac A","days":[]}`,
		"trailing data":  dayBody("Mac A", "2026-12-16", "h", rowOpus) + ` {"name":"second"}`,
		"long hash":      dayBody("Mac A", "2026-12-16", strings.Repeat("h", 65), rowOpus),
		"too many rows":  dayBody("Mac A", "2026-12-16", "h", strings.Repeat(rowCodex+",", maxRowsPerDay)+rowCodex),
	}
	for name, body := range cases {
		if status, reply := call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, body); status != http.StatusBadRequest {
			t.Errorf("%s: status %d (%s), want 400", name, status, reply)
		}
	}
	if status, _ := call(t, server, "PUT", "/v1/devices/short", testToken, dayBody("Mac", "2026-12-16", "h", rowOpus)); status != http.StatusBadRequest {
		t.Errorf("short device id: status %d", status)
	}
	if status, _ := call(t, server, "PUT", "/v1/devices/..%2F..%2Fetc-passwd", testToken, dayBody("Mac", "2026-12-16", "h", rowOpus)); status != http.StatusBadRequest {
		t.Errorf("path-like device id: status %d", status)
	}
	// 大小写不同的标识在不区分大小写的文件系统上会共用一个文件，所以只接受小写。
	if status, _ := call(t, server, "PUT", "/v1/devices/"+strings.ToUpper(deviceA), testToken, dayBody("Mac", "2026-12-16", "h", rowOpus)); status != http.StatusBadRequest {
		t.Errorf("uppercase device id: status %d", status)
	}
	reply := usage(t, server, "")
	if len(reply.Devices) != 1 || reply.Devices[0].Name != "Mac A" || len(reply.Devices[0].Days) != 1 ||
		string(reply.Devices[0].Days["2026-12-16"][0]) != normalized(t, rowOpus) {
		t.Fatalf("data changed by rejected uploads: %+v", reply.Devices)
	}
	_, state := call(t, server, "GET", "/v1/devices/"+deviceA, testToken, "")
	if !strings.Contains(string(state), `"2026-12-16":"h1"`) {
		t.Errorf("hash changed by rejected uploads: %s", state)
	}
}

// normalized 返回服务端保存一行时使用的写法（键按字典序）。
func normalized(t *testing.T, row string) string {
	t.Helper()
	var fields map[string]json.RawMessage
	if err := json.Unmarshal([]byte(row), &fields); err != nil {
		t.Fatal(err)
	}
	data, _ := json.Marshal(fields)
	return string(data)
}

func TestStoredRowsMatchWhatWasValidated(t *testing.T) {
	server := newTestServer(t, t.TempDir())
	// 重复的键：只保留最后一个，保存的内容与检查的内容一致。
	status, body := call(t, server, "PUT", "/v1/devices/"+deviceA, testToken,
		dayBody("Mac A", "2026-12-16", "h", `{"agent":"claudeCode","model":"m","input":5,"input":9}`))
	if status != http.StatusOK {
		t.Fatalf("duplicate keys: %d %s", status, body)
	}
	stored := string(usage(t, server, "").Devices[0].Days["2026-12-16"][0])
	if stored != `{"agent":"claudeCode","input":9,"model":"m"}` {
		t.Errorf("stored row: %s", stored)
	}
	// 最后一个值不合法时整行拒绝。
	if status, _ := call(t, server, "PUT", "/v1/devices/"+deviceA, testToken,
		dayBody("Mac A", "2026-12-16", "h", `{"agent":"claudeCode","model":"m","input":5,"input":-9}`)); status != http.StatusBadRequest {
		t.Errorf("duplicate key with a negative last value: status %d", status)
	}
}

func TestRequestLimits(t *testing.T) {
	server := newTestServer(t, t.TempDir())
	var days []string
	for i := 0; i <= maxDaysPerRequest; i++ {
		date := time.Date(2020, 1, 1, 0, 0, 0, 0, time.UTC).AddDate(0, 0, i).Format("2006-01-02")
		days = append(days, `"`+date+`":{"hash":"h","rows":[]}`)
	}
	if status, body := call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, `{"name":"Mac","days":{`+strings.Join(days, ",")+`}}`); status != http.StatusBadRequest || !strings.Contains(string(body), "days per request") {
		t.Errorf("too many days: %d %s", status, body)
	}
	if status, body := call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, `{"name":"Mac","days":{`+strings.Join(days[:maxDaysPerRequest], ",")+`}}`); status != http.StatusOK {
		t.Errorf("exactly the day limit: %d %s", status, body)
	}
	// 一个塞满极小元素的数组：必须在超过行数上限时就停下，而不是先全部读进内存。
	huge := `{"name":"Mac","days":{"2026-12-16":{"hash":"h","rows":[` + strings.Repeat("0,", 4<<20) + `0]}}}`
	if status, body := call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, huge); status != http.StatusBadRequest || !strings.Contains(string(body), "rows per day") {
		t.Errorf("huge row array: %d %s", status, body)
	}
	oversized := `{"name":"` + strings.Repeat("x", maxBodyBytes) + `","days":{}}`
	if status, _ := call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, oversized); status != http.StatusRequestEntityTooLarge {
		t.Errorf("oversized body: status %d", status)
	}
}

func TestUnreadableFilesAreSetAsideAtStartup(t *testing.T) {
	dir := t.TempDir()
	first := newTestServer(t, dir)
	call(t, first, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A", "2026-12-16", "h1", rowOpus))
	// 模拟断电留下的空文件、内容为 null 的文件、写到一半的临时文件，以及不相干的文件。
	os.WriteFile(filepath.Join(dir, deviceB+".json"), nil, 0o600)
	os.WriteFile(filepath.Join(dir, "33333333-cccc.json"), []byte("null"), 0o600)
	os.WriteFile(filepath.Join(dir, tempPrefix+"123"), []byte("{"), 0o600)
	os.WriteFile(filepath.Join(dir, "notes.txt"), []byte("keep me"), 0o600)

	second := newTestServer(t, dir)
	if reply := usage(t, second, ""); len(reply.Devices) != 1 || reply.Devices[0].ID != deviceA {
		t.Fatalf("after startup with bad files: %+v", reply.Devices)
	}
	for name, want := range map[string]bool{
		deviceB + ".json": false, deviceB + ".json.unreadable": true, "33333333-cccc.json.unreadable": true,
		tempPrefix + "123": false, "notes.txt": true,
	} {
		if _, err := os.Stat(filepath.Join(dir, name)); (err == nil) != want {
			t.Errorf("%s: exists=%v, want %v", name, err == nil, want)
		}
	}
	// 被挪开的那台机器可以重新上传。
	if status, body := call(t, second, "PUT", "/v1/devices/"+deviceB, testToken, dayBody("Mac B", "2026-12-16", "h2", rowCodex)); status != http.StatusOK {
		t.Errorf("re-upload after set-aside: %d %s", status, body)
	}
}

func TestEmptyDayAndNameOnlyUpdate(t *testing.T) {
	server := newTestServer(t, t.TempDir())
	call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A", "2026-12-16", "h1", rowOpus))
	// 只改名称：不带任何日期。
	if status, body := call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, `{"name":"书房的 Mac","days":{}}`); status != http.StatusOK || !strings.Contains(string(body), `"stored":1`) {
		t.Fatalf("rename: %d %s", status, body)
	}
	// 没有行的一天存成空数组。
	call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, `{"name":"书房的 Mac","days":{"2026-12-17":{"hash":"h0"}}}`)
	status, body := call(t, server, "GET", "/v1/usage", testToken, "")
	if status != http.StatusOK || !strings.Contains(string(body), `"2026-12-17":[]`) || !strings.Contains(string(body), "书房的 Mac") {
		t.Fatalf("usage: %d %s", status, body)
	}
}

func TestDeviceLimit(t *testing.T) {
	server := newTestServer(t, t.TempDir())
	for i := 0; i < maxDevices; i++ {
		id := "device-" + strings.Repeat("0", 3-len(itoa(i))) + itoa(i) + "-abcdef"
		if status, body := call(t, server, "PUT", "/v1/devices/"+id, testToken, `{"name":"Mac","days":{}}`); status != http.StatusOK {
			t.Fatalf("device %d: %d %s", i, status, body)
		}
	}
	if status, _ := call(t, server, "PUT", "/v1/devices/one-device-too-many", testToken, `{"name":"Mac","days":{}}`); status != http.StatusConflict {
		t.Errorf("over the limit: status %d, want 409", status)
	}
	// 已有的机器仍可更新。
	if status, _ := call(t, server, "PUT", "/v1/devices/device-000-abcdef", testToken, `{"name":"Mac","days":{}}`); status != http.StatusOK {
		t.Errorf("existing device at the limit: status %d", status)
	}
}

func itoa(value int) string {
	data, _ := json.Marshal(value)
	return string(data)
}

func TestGzipWhenAccepted(t *testing.T) {
	server := newTestServer(t, t.TempDir())
	call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A", "2026-12-16", "h1", rowOpus))
	request, _ := http.NewRequest("GET", server.URL+"/v1/usage", nil)
	request.Header.Set("Authorization", "Bearer "+testToken)
	request.Header.Set("Accept-Encoding", "gzip")
	response, err := (&http.Transport{DisableCompression: true}).RoundTrip(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.Header.Get("Content-Encoding") != "gzip" {
		t.Fatalf("Content-Encoding %q", response.Header.Get("Content-Encoding"))
	}
	reader, err := gzip.NewReader(response.Body)
	if err != nil {
		t.Fatal(err)
	}
	data, _ := io.ReadAll(reader)
	if !bytes.Contains(data, []byte(`"Mac A"`)) {
		t.Errorf("body: %s", data)
	}
}

func TestUpdatedUsesTheServerClock(t *testing.T) {
	data, err := openStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	service := newAPI(data, testToken)
	service.now = func() time.Time { return time.Unix(1_800_000_000, 0) }
	server := httptest.NewServer(service.handler())
	defer server.Close()
	call(t, server, "PUT", "/v1/devices/"+deviceA, testToken, dayBody("Mac A", "2026-12-16", "h1", rowOpus))
	if reply := usage(t, server, ""); reply.Devices[0].Updated != 1_800_000_000 {
		t.Errorf("updated %d", reply.Devices[0].Updated)
	}
}

func TestTokenLoading(t *testing.T) {
	t.Setenv("LOCKGATE_USAGE_TOKEN", "short")
	if _, err := loadToken(""); err == nil {
		t.Error("short token accepted")
	}
	t.Setenv("LOCKGATE_USAGE_TOKEN", "  "+testToken+"\n")
	if token, err := loadToken(""); err != nil || token != testToken {
		t.Errorf("env token: %q %v", token, err)
	}
	file := filepath.Join(t.TempDir(), "token")
	os.WriteFile(file, []byte("file-token-0123456789\n"), 0o600)
	if token, err := loadToken(file); err != nil || token != "file-token-0123456789" {
		t.Errorf("file token: %q %v", token, err)
	}
	os.WriteFile(file, []byte("has spaces in the token\n"), 0o600)
	if _, err := loadToken(file); err == nil {
		t.Error("token with spaces accepted")
	}
}
