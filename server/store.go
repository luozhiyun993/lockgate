package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	maxDevices       = 50
	maxDaysPerDevice = 5000
	// 一台机器全部记录编码后的大小上限。正常用量远小于此；用来挡住内容异常庞大的上传。
	maxDeviceBytes = 64 << 20
)

var errTooManyDevices = errors.New("too many devices")
var errTooManyDays = errors.New("too many days for this device")
var errDeviceTooLarge = errors.New("too much data for this device")

// day 是一台机器一天的用量。行的内容由客户端定义，这里原样保存。
type day struct {
	Hash string  `json:"hash"`
	Rows rowList `json:"rows"`
}

type device struct {
	ID      string         `json:"id"`
	Name    string         `json:"name"`
	Updated int64          `json:"updated"`
	Days    map[string]day `json:"days"`
}

// store 把每台机器存成数据目录下的一个 JSON 文件，启动时全部读入内存。
type store struct {
	mu      sync.RWMutex
	dir     string
	devices map[string]*device
}

func openStore(dir string) (*store, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	s := &store{dir: dir, devices: map[string]*device{}}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	for _, entry := range entries {
		path := filepath.Join(dir, entry.Name())
		if !entry.IsDir() && strings.HasPrefix(entry.Name(), tempPrefix) {
			// 上次写到一半就退出时留下的临时文件。
			os.Remove(path)
			continue
		}
		id, isDevice := strings.CutSuffix(entry.Name(), ".json")
		if entry.IsDir() || !isDevice || !deviceIDPattern.MatchString(id) {
			continue
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		var d device
		if err := json.Unmarshal(data, &d); err != nil || d.Days == nil {
			// 一个读不出来的文件（例如断电时写坏的）不该让所有机器都无法使用：把它挪到一边留待人工查看，继续启动。
			// 那台 Mac 下次同步时会发现服务端没有它的记录，把本机还有的日期重新上传。
			aside := path + ".unreadable"
			if moveErr := os.Rename(path, aside); moveErr != nil {
				return nil, fmt.Errorf("%s: %v（也无法移开：%w）", entry.Name(), err, moveErr)
			}
			log.Printf("警告：%s 无法读取（%v），已改名为 %s 并跳过", entry.Name(), err, filepath.Base(aside))
			continue
		}
		d.ID = id
		for date, content := range d.Days {
			if !validDate(date) {
				delete(d.Days, date)
			} else if content.Rows == nil {
				content.Rows = rowList{}
				d.Days[date] = content
			}
		}
		s.devices[id] = &d
	}
	return s, nil
}

const tempPrefix = ".tmp-"

// save 先写临时文件、落盘后再改名，进程中途退出或断电都不会留下写了一半的文件。调用方需持有写锁。
func (s *store) save(d *device) error {
	data, err := json.Marshal(d)
	if err != nil {
		return err
	}
	if len(data) > maxDeviceBytes {
		return errDeviceTooLarge
	}
	path := filepath.Join(s.dir, d.ID+".json")
	temp, err := os.CreateTemp(s.dir, tempPrefix+"*")
	if err != nil {
		return err
	}
	defer os.Remove(temp.Name())
	if _, err := temp.Write(data); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Sync(); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Close(); err != nil {
		return err
	}
	return os.Rename(temp.Name(), path)
}

// put 替换这台机器在这些日期的内容，其他日期不动。返回这台机器现有的天数。
func (s *store) put(id, name string, days uploadDays, now time.Time) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	current, exists := s.devices[id]
	if !exists && len(s.devices) >= maxDevices {
		return 0, errTooManyDevices
	}
	// 在副本上修改，保存成功后才替换内存里的内容。
	next := &device{ID: id, Name: name, Updated: now.Unix(), Days: map[string]day{}}
	if exists {
		for date, content := range current.Days {
			next.Days[date] = content
		}
	}
	for date, content := range days {
		next.Days[date] = content
	}
	if len(next.Days) > maxDaysPerDevice {
		return 0, errTooManyDays
	}
	if err := s.save(next); err != nil {
		return 0, err
	}
	s.devices[id] = next
	return len(next.Days), nil
}

func (s *store) remove(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, exists := s.devices[id]; !exists {
		return nil
	}
	if err := os.Remove(filepath.Join(s.dir, id+".json")); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	delete(s.devices, id)
	return nil
}

type deviceState struct {
	Name *string           `json:"name,omitempty"`
	Days map[string]string `json:"days"`
}

// state 返回这台机器的名称和各天的内容哈希；没见过的机器返回空状态。
func (s *store) state(id string) deviceState {
	s.mu.RLock()
	defer s.mu.RUnlock()
	result := deviceState{Days: map[string]string{}}
	if d, exists := s.devices[id]; exists {
		result.Name = &d.Name
		for date, content := range d.Days {
			result.Days[date] = content.Hash
		}
	}
	return result
}

type deviceUsage struct {
	ID      string             `json:"id"`
	Name    string             `json:"name"`
	Updated int64              `json:"updated"`
	Days    map[string]rowList `json:"days"`
}

// usage 返回全部机器在 since（含）之后的用量，按名称排序；since 为空时不设限。
func (s *store) usage(since string) []deviceUsage {
	s.mu.RLock()
	defer s.mu.RUnlock()
	result := make([]deviceUsage, 0, len(s.devices))
	for _, d := range s.devices {
		entry := deviceUsage{ID: d.ID, Name: d.Name, Updated: d.Updated, Days: map[string]rowList{}}
		for date, content := range d.Days {
			if date >= since {
				entry.Days[date] = content.Rows
			}
		}
		result = append(result, entry)
	}
	sort.Slice(result, func(i, j int) bool {
		if result[i].Name != result[j].Name {
			return result[i].Name < result[j].Name
		}
		return result[i].ID < result[j].ID
	})
	return result
}
