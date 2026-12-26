// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"errors"
	"runtime"
	"strings"
	"sync/atomic"
	"syscall"
	"unsafe"

	"pocketdive.local/host/cmd/pocketdive/internal/chatgpt"

	"golang.org/x/sys/windows"
)

type chatReply struct {
	run    uint64
	result chatgpt.Result
}

var (
	// chatRun changes when sharing stops, the viewer changes, or the mic is
	// muted during a launch.
	chatRun    atomic.Uint64
	chatBusy   bool // window thread only
	chatDone   = make(chan chatReply, 1)
	launchChat = openChat
)

// pollChat runs on the window thread. The lookup and launch do not.
func pollChat() {
	select {
	case reply := <-chatDone:
		chatBusy = false
		if reply.run == chatRun.Load() {
			state.Chat = reply.result
		}
	default:
	}
	if chatBusy || !state.TakeChat() {
		return
	}
	chatBusy = true
	run, launch := chatRun.Load(), launchChat
	go func() {
		chatDone <- chatReply{run, launch(func() bool { return chatRun.Load() == run })}
	}()
}

func openChat(wanted func() bool) chatgpt.Result {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	// S_FALSE (1) also succeeds and needs the matching CoUninitialize.
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil && err != syscall.Errno(1) {
		return chatgpt.Failed
	}
	defer windows.CoUninitialize()
	return chatgpt.Open(windowsApps{}, wanted)
}

var (
	kernel            = windows.NewLazySystemDLL("kernel32.dll")
	packagesByFamily  = kernel.NewProc("GetPackagesByPackageFamily")
	openPackageInfo   = kernel.NewProc("OpenPackageInfoByFullName")
	closePackageInfo  = kernel.NewProc("ClosePackageInfo")
	packageAppIDs     = kernel.NewProc("GetPackageApplicationIds")
	processFamilyName = kernel.NewProc("GetPackageFamilyName")
	createInstance    = windows.NewLazySystemDLL("ole32.dll").NewProc("CoCreateInstance")
)

const (
	insufficientBuffer = 122
	noPackage          = 15700
)

var errApps = errors.New("Windows app lookup failed")

type windowsApps struct{}

func (windowsApps) Running(family string) (bool, error) {
	if processFamilyName.Find() != nil {
		return false, errApps
	}
	var session uint32
	if err := windows.ProcessIdToSessionId(windows.GetCurrentProcessId(), &session); err != nil {
		return false, err
	}
	snapshot, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return false, err
	}
	defer windows.CloseHandle(snapshot)
	// An unreadable process must not hide a readable match further on, and with
	// no match it leaves the answer unknown.
	var unknown error
	var entry windows.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	for err = windows.Process32First(snapshot, &entry); err == nil; err = windows.Process32Next(snapshot, &entry) {
		if !chatgpt.AppExecutable(windows.UTF16ToString(entry.ExeFile[:])) {
			continue
		}
		var owner uint32
		if err := windows.ProcessIdToSessionId(entry.ProcessID, &owner); err != nil {
			if err != windows.ERROR_INVALID_PARAMETER { // It did not exit.
				unknown = err
			}
			continue
		}
		if owner != session {
			continue
		}
		found, err := processInFamily(entry.ProcessID, family)
		if found {
			return true, nil
		}
		if err != nil {
			unknown = err
		}
	}
	if err != windows.ERROR_NO_MORE_FILES {
		return false, err
	}
	return false, unknown
}

func processInFamily(pid uint32, family string) (bool, error) {
	process, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err == windows.ERROR_INVALID_PARAMETER {
		return false, nil // It exited.
	}
	if err != nil {
		return false, err
	}
	defer windows.CloseHandle(process)
	var name [128]uint16
	length := uint32(len(name))
	result, _, _ := processFamilyName.Call(uintptr(process), uintptr(unsafe.Pointer(&length)), uintptr(unsafe.Pointer(&name[0])))
	switch result {
	case 0:
		return strings.EqualFold(windows.UTF16ToString(name[:]), family), nil
	case noPackage:
		return false, nil
	}
	return false, errApps
}

// AppIDs asks Windows for the current user's installed package, then for its
// AppUserModelIDs. No paths, shell or name search are involved.
func (windowsApps) AppIDs(family string) ([]string, error) {
	for _, proc := range []*windows.LazyProc{packagesByFamily, openPackageInfo, closePackageInfo, packageAppIDs} {
		if proc.Find() != nil {
			return nil, errApps
		}
	}
	name, err := windows.UTF16PtrFromString(family)
	if err != nil {
		return nil, err
	}
	var count, length uint32
	result, _, _ := packagesByFamily.Call(uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&count)), 0, uintptr(unsafe.Pointer(&length)), 0)
	if result == 0 && count == 0 {
		return nil, nil
	}
	if result != insufficientBuffer || count == 0 || length == 0 {
		return nil, errApps
	}
	names, text := make([]*uint16, count), make([]uint16, length)
	result, _, _ = packagesByFamily.Call(uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&count)), uintptr(unsafe.Pointer(&names[0])),
		uintptr(unsafe.Pointer(&length)), uintptr(unsafe.Pointer(&text[0])))
	if result != 0 || count == 0 || int(count) > len(names) {
		return nil, errApps
	}
	// Resource packages share the family. Only the main package has the app.
	full := make([]string, count)
	for i := range full {
		full[i] = windows.UTF16PtrToString(names[i])
	}
	index, ok := chatgpt.MainPackage(family, full)
	if !ok {
		return nil, errApps
	}
	var info uintptr
	result, _, _ = openPackageInfo.Call(uintptr(unsafe.Pointer(names[index])), 0, uintptr(unsafe.Pointer(&info)))
	runtime.KeepAlive(text)
	if result != 0 {
		return nil, errApps
	}
	defer closePackageInfo.Call(info)
	var size, apps uint32
	result, _, _ = packageAppIDs.Call(info, uintptr(unsafe.Pointer(&size)), 0, uintptr(unsafe.Pointer(&apps)))
	if result != insufficientBuffer || size == 0 {
		return nil, errApps
	}
	// The buffer holds an array of string pointers followed by the strings.
	// uintptr elements keep it aligned; offsets avoid unsafe pointer rebuilding.
	word := unsafe.Sizeof(uintptr(0))
	buffer := make([]uintptr, (uintptr(size)+word-1)/word)
	result, _, _ = packageAppIDs.Call(info, uintptr(unsafe.Pointer(&size)), uintptr(unsafe.Pointer(&buffer[0])), uintptr(unsafe.Pointer(&apps)))
	if result != 0 || uintptr(apps) > uintptr(len(buffer)) {
		return nil, errApps
	}
	chars := unsafe.Slice((*uint16)(unsafe.Pointer(&buffer[0])), uintptr(len(buffer))*word/2)
	base := uintptr(unsafe.Pointer(&buffer[0]))
	ids := make([]string, 0, apps)
	for _, address := range buffer[:apps] {
		offset := (address - base) / 2
		if address < base || offset >= uintptr(len(chars)) {
			return nil, errApps
		}
		ids = append(ids, windows.UTF16ToString(chars[offset:]))
	}
	return ids, nil
}

// IApplicationActivationManager, from shobjidl_core.h.
type activationManager struct {
	vtbl *struct {
		QueryInterface, AddRef, Release                           uintptr
		ActivateApplication, ActivateForFile, ActivateForProtocol uintptr
	}
}

func (windowsApps) Activate(id string) error {
	class, err := windows.GUIDFromString("{45BA127D-10A8-46EA-8AB7-56EA9078943C}")
	if err != nil {
		return err
	}
	iid, err := windows.GUIDFromString("{2E941141-7F97-4756-BA1D-9DECDE894A3D}")
	if err != nil {
		return err
	}
	app, err := windows.UTF16PtrFromString(id)
	if err != nil {
		return err
	}
	if createInstance.Find() != nil {
		return errApps
	}
	var manager *activationManager
	const localServer, noErrorUI = 4, 2
	result, _, _ := createInstance.Call(uintptr(unsafe.Pointer(&class)), 0, localServer, uintptr(unsafe.Pointer(&iid)), uintptr(unsafe.Pointer(&manager)))
	if int32(result) < 0 || manager == nil {
		return errApps
	}
	defer syscall.SyscallN(manager.vtbl.Release, uintptr(unsafe.Pointer(manager)))
	var pid uint32
	result, _, _ = syscall.SyscallN(manager.vtbl.ActivateApplication, uintptr(unsafe.Pointer(manager)),
		uintptr(unsafe.Pointer(app)), 0, noErrorUI, uintptr(unsafe.Pointer(&pid)))
	runtime.KeepAlive(app)
	if int32(result) < 0 {
		return errApps
	}
	return nil
}
