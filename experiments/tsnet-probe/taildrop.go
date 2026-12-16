package main

import (
	"context"
	"encoding/base64"
	"io"
	"net/http"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"
	"unicode/utf8"

	"tailscale.com/client/tailscale/apitype"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
)

// The containing app and the VPN extension can have separate sandboxes. Never
// accept a local path over IPC or require access to a shared app-group directory.
const taildropChunk = 48 * 1024
const taildropIdle = 5 * time.Minute

var transferID = regexp.MustCompile("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

type taildropFields struct {
	ID     string `json:"id"`
	Target string `json:"target"`
	Name   string `json:"name"`
	Size   string `json:"size"`
	Offset string `json:"offset"`
	Data   string `json:"data"`
}

type taildropTarget struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	IP   string `json:"ip"`
}

type taildropFile struct {
	Name string `json:"name"`
	Size int64  `json:"size"`
}

type taildropReply struct {
	OK      bool             `json:"ok"`
	Error   string           `json:"error,omitempty"`
	State   string           `json:"state,omitempty"`
	Offset  int64            `json:"offset"`
	Size    int64            `json:"size"`
	EOF     bool             `json:"eof"`
	Data    string           `json:"data"`
	Targets []taildropTarget `json:"targets"`
	Files   []taildropFile   `json:"files"`
}

type taildropAPI interface {
	Status(context.Context) (*ipnstate.Status, error)
	WaitingFiles(context.Context) ([]apitype.WaitingFile, error)
	GetWaitingFile(context.Context, string) (io.ReadCloser, int64, error)
	DeleteWaitingFile(context.Context, string) error
	PushFile(context.Context, tailcfg.StableNodeID, int64, string, io.Reader) error
}

func taildropError(reason string) taildropReply {
	return taildropReply{State: "error", Error: reason}
}

// Match the native receiver's basename rules. In particular never expose the
// internal partial / deletion markers as files that an app may read or delete.
func taildropName(name string) bool {
	if name == "" || name == "." || name == ".." || len(name) > 255 ||
		!utf8.ValidString(name) || strings.TrimSpace(name) != name ||
		strings.HasSuffix(name, ".partial") || strings.HasSuffix(name, ".deleted") ||
		strings.ContainsAny(name, "/\\:*\"<>|") {
		return false
	}
	for _, r := range name {
		if !unicode.IsGraphic(r) {
			return false
		}
	}
	return true
}

// The registered Tailscale extension computes TaildropTarget from the live
// netmap, PeerAPI, backend state and capability. Restrict it further to our
// own online devices, even when the ACL permits sharing across accounts.
func taildropTargets(ctx context.Context, lc taildropAPI) ([]taildropTarget, string) {
	st, err := lc.Status(ctx)
	if err != nil || st == nil || st.BackendState != "Running" || st.Self == nil || st.Self.UserID == 0 {
		return nil, "Дождитесь подключения к сети Tailscale"
	}
	targets := []taildropTarget{}
	for _, p := range currentDevicePeers(st) {
		if p.UserID != st.Self.UserID {
			continue
		}
		if p.TaildropTarget == ipnstate.TaildropTargetMissingCap {
			return targets, "Сервер управления не разрешил передачу файлов Taildrop"
		}
		if !p.Online || p.TaildropTarget != ipnstate.TaildropTargetAvailable {
			continue
		}
		name := devicePeerName(p)
		ip := p.TailscaleIPs[0].String()
		if name == "" {
			name = ip
		}
		targets = append(targets, taildropTarget{string(p.ID), name, ip})
	}
	sort.Slice(targets, func(i, j int) bool {
		if targets[i].Name == targets[j].Name {
			return targets[i].ID < targets[j].ID
		}
		return targets[i].Name < targets[j].Name
	})
	return targets, ""
}

func taildropRecipient(ctx context.Context, lc taildropAPI, target string) string {
	targets, problem := taildropTargets(ctx, lc)
	if problem != "" {
		return problem
	}
	for _, t := range targets {
		if t.ID == target {
			return ""
		}
	}
	return "Устройство недоступно. Выберите своё устройство в сети с поддержкой Taildrop"
}

type taildropStore struct {
	dir    string
	mu     sync.Mutex
	jobs   map[string]*taildropJob
	closed bool
}

type taildropJob struct {
	cancel                       context.CancelFunc
	expiry                       *time.Timer
	state, name, target, problem string
	size, offset                 int64
	file                         *os.File
	removeOnClose                bool
	stream                       io.ReadCloser
	sent                         atomic.Int64
}

func (j *taildropJob) release() {
	if j.cancel != nil {
		j.cancel()
		j.cancel = nil
	}
	if j.file != nil {
		j.file.Close()
		// On iOS the file is unlinked at creation. Windows needs a closed handle.
		if j.removeOnClose {
			_ = os.Remove(j.file.Name())
		}
		j.file = nil
	}
	if j.stream != nil {
		j.stream.Close()
		j.stream = nil
	}
}

func (s *taildropStore) removeLocked(id string) {
	if j := s.jobs[id]; j != nil {
		if j.expiry != nil {
			j.expiry.Stop()
		}
		j.release()
		delete(s.jobs, id)
	}
}

func (s *taildropStore) close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.closed = true
	for id := range s.jobs {
		s.removeLocked(id)
	}
}

func (s *taildropStore) touchLocked(id string, j *taildropJob) {
	if j.expiry != nil {
		j.expiry.Stop()
	}
	// Compare the timer itself so an already queued callback can never
	// remove a refreshed job or a later transfer with the same ID.
	var timer *time.Timer
	timer = time.AfterFunc(taildropIdle, func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.jobs[id] == j && j.expiry == timer {
			s.removeLocked(id)
		}
	})
	j.expiry = timer
}

func (j *taildropJob) progress() taildropReply {
	n := j.offset
	if j.state != "staging" {
		n = j.sent.Load()
	}
	return taildropReply{OK: j.problem == "", State: j.state, Error: j.problem, Offset: n, Size: j.size}
}

type taildropReader struct {
	reader io.Reader
	count  *atomic.Int64
}

func (r taildropReader) Read(p []byte) (int, error) {
	n, err := r.reader.Read(p)
	r.count.Add(int64(n))
	return n, err
}

// Never hold the store mutex during network transfer. Only a successful
// PeerAPI response is considered delivery, not merely reading the last byte.
func (s *taildropStore) send(ctx context.Context, lc taildropAPI, id string, j *taildropJob, file *os.File) {
	check, cancel := context.WithTimeout(ctx, 8*time.Second)
	problem := taildropRecipient(check, lc, j.target)
	cancel()
	if problem == "" {
		var body io.Reader = taildropReader{file, &j.sent}
		if j.size == 0 {
			body = http.NoBody
		}
		if err := lc.PushFile(ctx, tailcfg.StableNodeID(j.target), j.size, j.name, body); err != nil || j.sent.Load() != j.size {
			problem = "Устройство не подтвердило получение файла. Проверьте подключение и доступность Taildrop"
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.jobs[id] != j {
		return
	}
	j.release()
	j.state = "done"
	if problem != "" {
		j.state, j.problem = "error", problem
	}
	s.touchLocked(id, j)
}

func (s *taildropStore) dispatch(parent context.Context, lc taildropAPI, action string, q taildropFields) taildropReply {
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
	defer cancel()
	if parent.Err() != nil {
		return taildropError("VPN отключён")
	}
	if action == "taildrop-list" || action == "taildrop-delete" {
		files, err := lc.WaitingFiles(ctx)
		if err != nil {
			return taildropError("Не удалось открыть входящие файлы Taildrop")
		}
		inbox := []taildropFile{}
		for _, f := range files {
			if !taildropName(f.Name) || f.Size < 0 {
				continue
			}
			if action == "taildrop-delete" && f.Name == q.Name {
				if q.Size != "" && q.Size != strconv.FormatInt(f.Size, 10) {
					return taildropError("Файл изменился. Обновите список входящих")
				}
				if err := lc.DeleteWaitingFile(ctx, f.Name); err != nil {
					return taildropError("Не удалось удалить файл")
				}
				return taildropReply{OK: true}
			}
			inbox = append(inbox, taildropFile{f.Name, f.Size})
		}
		if action == "taildrop-delete" {
			return taildropError("Файл не найден во входящих")
		}
		targets, problem := taildropTargets(ctx, lc)
		if problem != "" && len(inbox) == 0 {
			return taildropError(problem)
		}
		return taildropReply{OK: true, Files: inbox, Targets: targets}
	}
	id := strings.ToLower(q.ID)
	if !transferID.MatchString(id) {
		return taildropError("Неверный идентификатор передачи")
	}
	if action == "taildrop-begin" {
		if problem := taildropRecipient(ctx, lc, q.Target); problem != "" {
			return taildropError(problem)
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || parent.Err() != nil {
		return taildropError("VPN отключён")
	}
	if action == "taildrop-cancel" {
		s.removeLocked(id)
		return taildropReply{OK: true}
	}
	offset, offsetErr := strconv.ParseInt(q.Offset, 10, 64)
	j := s.jobs[id]
	if action == "taildrop-begin" || (action == "taildrop-read" && j == nil && offsetErr == nil && offset == 0) {
		if j != nil {
			return taildropError("Передача уже существует")
		}
		if !taildropName(q.Name) {
			return taildropError("Недопустимое имя файла для Taildrop")
		}
		if s.jobs == nil {
			s.jobs = make(map[string]*taildropJob)
		}
		if len(s.jobs) >= 8 {
			for key, old := range s.jobs {
				if old.state == "done" || old.state == "error" {
					s.removeLocked(key)
					break
				}
			}
			if len(s.jobs) >= 8 {
				return taildropError("Слишком много передач. Завершите одну из них")
			}
		}
		j = &taildropJob{name: q.Name, target: q.Target}
		if action == "taildrop-begin" {
			size, err := strconv.ParseInt(q.Size, 10, 64)
			if err != nil || size < 0 {
				return taildropError("Неверный размер файла")
			}
			f, err := os.CreateTemp(s.dir, "zheadscale-taildrop-*")
			if err != nil {
				return taildropError("Не удалось создать временный файл. Проверьте свободное место")
			}
			// Unlink immediately on iOS, so process death also discards private data.
			j.removeOnClose = os.Remove(f.Name()) != nil
			j.state, j.file, j.size = "staging", f, size
		} else {
			streamCtx, stop := context.WithCancel(parent)
			timer := time.AfterFunc(8*time.Second, stop)
			rc, size, err := lc.GetWaitingFile(streamCtx, q.Name)
			timer.Stop()
			if err != nil || size < 0 || rc == nil {
				stop()
				if rc != nil {
					rc.Close()
				}
				return taildropError("Не удалось открыть входящий файл")
			}
			j.state, j.stream, j.size, j.cancel = "reading", rc, size, stop
		}
		s.jobs[id] = j
		s.touchLocked(id, j)
	}
	if j == nil {
		return taildropError("Передача завершена или устарела. Начните заново")
	}
	switch action {
	case "taildrop-begin", "taildrop-progress":
		if j.state == "reading" {
			return taildropError("Для чтения укажите смещение")
		}
	case "taildrop-upload":
		if j.state != "staging" || offsetErr != nil || offset != j.offset {
			return taildropError("Нарушена последовательность частей файла")
		}
		if len(q.Data) > base64.StdEncoding.EncodedLen(taildropChunk) {
			return taildropError("Слишком большая часть файла")
		}
		buf, err := base64.StdEncoding.Strict().DecodeString(q.Data)
		if err != nil || int64(len(buf)) > j.size-j.offset {
			return taildropError("Неверные данные файла")
		}
		if _, err := j.file.Write(buf); err != nil {
			s.removeLocked(id)
			return taildropError("Не удалось записать файл. Проверьте свободное место")
		}
		j.offset += int64(len(buf))
		s.touchLocked(id, j)
	case "taildrop-send":
		if j.state != "staging" || j.offset != j.size {
			return taildropError("Файл ещё не подготовлен или уже отправляется")
		}
		if _, err := j.file.Seek(0, io.SeekStart); err != nil {
			s.removeLocked(id)
			return taildropError("Не удалось прочитать подготовленный файл")
		}
		sendCtx, stop := context.WithCancel(parent)
		j.state, j.cancel = "sending", stop
		go s.send(sendCtx, lc, id, j, j.file)
	case "taildrop-read":
		if j.state != "reading" || q.Name != j.name || offsetErr != nil || offset != j.offset {
			return taildropError("Нарушена последовательность чтения файла")
		}
		buf := make([]byte, min(int64(taildropChunk), j.size-j.offset))
		timer := time.AfterFunc(8*time.Second, j.cancel)
		_, err := io.ReadFull(j.stream, buf)
		timer.Stop()
		if err != nil {
			s.removeLocked(id)
			return taildropError("Не удалось дочитать файл. Оригинал остался во входящих")
		}
		j.offset += int64(len(buf))
		eof := j.offset == j.size
		if eof {
			s.removeLocked(id)
		} else {
			s.touchLocked(id, j)
		}
		return taildropReply{OK: true, Offset: j.offset, Size: j.size, EOF: eof, Data: base64.StdEncoding.EncodeToString(buf)}
	default:
		return taildropError("Неизвестная команда Taildrop")
	}
	if j.state == "sending" {
		s.touchLocked(id, j)
	}
	return j.progress()
}
