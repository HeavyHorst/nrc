package upload

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/heavyhorst/nrc/protocol-go"
)

const (
	MaxFileSize       = 100 * 1024 * 1024 // 100 MB
	MaxAttachmentsCmd = 10
	RequestTimeout    = 30 * time.Second
)

// UploadResponse is the server response for a successful upload
type UploadResponse struct {
	FileId     string `json:"fileId"`
	Filename   string `json:"filename"`
	Size       int64  `json:"size"`
	MimeType   string `json:"mimeType"`
	UploadedAt int64  `json:"uploadedAt"`
}

// UploadFile uploads a file to the proxy service and returns attachment metadata
func UploadFile(filePath, proxyURL, workspace string) (*protocol.Attachment, error) {
	return uploadFile(filePath, proxyURL, workspace, nil, "")
}

// Pending pins the bytes before the request referencing them is journaled.
type Pending struct {
	Path       string
	Digest     [32]byte
	Attachment protocol.Attachment
}

func Prepare(path string) (Pending, error) {
	// Clean/Abs can remove a symlink followed by .. before the OS sees it.
	if !filepath.IsAbs(path) {
		cwd, err := os.Getwd()
		if err != nil {
			return Pending{}, err
		}
		if filepath.VolumeName(path) != "" || (len(path) > 0 && os.IsPathSeparator(path[0])) {
			return Pending{}, fmt.Errorf("use a fully qualified file path")
		}
		path = cwd + string(os.PathSeparator) + path
	}
	if !utf8.ValidString(path) || strings.ContainsAny(filepath.Base(path), "\r\n") {
		return Pending{}, fmt.Errorf("invalid recovery file path")
	}
	info, err := os.Stat(path)
	if err != nil {
		return Pending{}, err
	}
	if !info.Mode().IsRegular() || info.Size() > MaxFileSize {
		return Pending{}, fmt.Errorf("expected a regular file of at most 100 MB")
	}
	f, err := os.Open(path)
	if err != nil {
		return Pending{}, err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, io.LimitReader(f, MaxFileSize+1))
	if err != nil {
		return Pending{}, err
	}
	if n != info.Size() {
		return Pending{}, fmt.Errorf("file changed while preparing upload")
	}
	p := Pending{Path: path, Digest: [32]byte(h.Sum(nil))}
	// Match generateFileID and multipart.CreateFormFile in the NRC proxy path.
	p.Attachment = protocol.Attachment{FileId: fmt.Sprintf("att_%x", p.Digest[:16]), Filename: filepath.Base(path), Size: uint64(n), MimeType: "application/octet-stream", UploadedAt: time.Now().UnixNano()}
	return p, nil
}

// A confirmed but unreferenced upload may have been quarantined by offline GC.
func (p Pending) Available(proxyURL string) (bool, error) {
	req, err := http.NewRequest(http.MethodHead, FileURL(p.Attachment, proxyURL), nil)
	if err != nil {
		return false, err
	}
	req.Header.Set("Cache-Control", "no-cache")
	// A prior republication can die between rename and directory sync.
	req.Header.Set("X-NRC-Confirm-Upload", "1")
	client := http.Client{Timeout: RequestTimeout, CheckRedirect: noRedirect}
	resp, err := client.Do(req)
	if err != nil {
		return false, err
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusNotFound:
		return false, nil
	case http.StatusOK:
		return resp.ContentLength == int64(p.Attachment.Size), nil
	default:
		return false, fmt.Errorf("checking saved upload: %s", resp.Status)
	}
}

func noRedirect(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }

func (p Pending) Publish(proxyURL, workspace, scope string) error {
	att, err := uploadFile(p.Path, proxyURL, workspace, &p, scope)
	if err != nil {
		return err
	}
	if att.FileId != p.Attachment.FileId || att.Size != p.Attachment.Size || att.Filename != p.Attachment.Filename || att.MimeType != p.Attachment.MimeType {
		return fmt.Errorf("upload receipt does not match prepared attachment")
	}
	return nil
}

func uploadFile(filePath, proxyURL, workspace string, pending *Pending, scope string) (*protocol.Attachment, error) {
	if proxyURL == "" {
		return nil, fmt.Errorf("proxy URL not configured (set PROXY_URL environment variable)")
	}
	proxyURL = strings.TrimRight(proxyURL, "/")

	// Validate file exists
	fileInfo, err := os.Stat(filePath)
	if err != nil {
		return nil, fmt.Errorf("file not found: %v", err)
	}

	// Check file size
	if pending != nil && !fileInfo.Mode().IsRegular() {
		return nil, fmt.Errorf("recovery source must be a regular file")
	}
	if fileInfo.Size() > MaxFileSize {
		sizeMB := float64(fileInfo.Size()) / 1024 / 1024
		return nil, fmt.Errorf("file exceeds 100 MB limit (%.1f MB)", sizeMB)
	}

	// Open file
	file, err := os.Open(filePath)
	if err != nil {
		return nil, fmt.Errorf("cannot open file: %v", err)
	}
	defer file.Close()

	// Create multipart request
	body := &bytes.Buffer{}
	writer := multipart.NewWriter(body)

	// Add file
	part, err := writer.CreateFormFile("file", filepath.Base(filePath))
	if err != nil {
		return nil, fmt.Errorf("cannot create form field: %v", err)
	}

	start := body.Len()
	if _, err := io.Copy(part, io.LimitReader(file, MaxFileSize+1)); err != nil {
		return nil, fmt.Errorf("cannot read file: %v", err)
	}
	if body.Len()-start > MaxFileSize || (pending != nil && sha256.Sum256(body.Bytes()[start:]) != pending.Digest) {
		return nil, fmt.Errorf("file changed since upload preparation")
	}

	// Close multipart
	if err := writer.Close(); err != nil {
		return nil, fmt.Errorf("cannot close multipart: %v", err)
	}

	// Make request
	req, err := http.NewRequest("POST", proxyURL+"/upload?workspace="+url.QueryEscape(workspace), body)
	if err != nil {
		return nil, fmt.Errorf("cannot create request: %v", err)
	}

	req.Header.Set("Content-Type", writer.FormDataContentType())

	client := &http.Client{Timeout: RequestTimeout}
	if pending != nil {
		req.Header.Set("X-NRC-If-Recovery-Scope", scope)
		client.CheckRedirect = noRedirect
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("upload failed: %v", err)
	}
	defer resp.Body.Close()

	// Check status
	if resp.StatusCode != http.StatusOK {
		respBody, _ := io.ReadAll(resp.Body)
		return nil, fmt.Errorf("upload failed with status %d: %s", resp.StatusCode, string(respBody))
	}

	// Parse response
	var uploadResp UploadResponse
	if err := json.NewDecoder(resp.Body).Decode(&uploadResp); err != nil {
		return nil, fmt.Errorf("invalid upload response: %v", err)
	}

	// Validate response
	if uploadResp.Size < 0 {
		return nil, fmt.Errorf("invalid upload response: negative size")
	}
	if uploadResp.FileId == "" || uploadResp.Filename == "" {
		return nil, fmt.Errorf("invalid upload response: missing fileId or filename")
	}

	return &protocol.Attachment{
		FileId:     uploadResp.FileId,
		Filename:   uploadResp.Filename,
		Size:       uint64(uploadResp.Size),
		MimeType:   uploadResp.MimeType,
		UploadedAt: uploadResp.UploadedAt,
	}, nil
}

// UploadFiles uploads multiple files and returns attachments
func UploadFiles(filePaths []string, proxyURL, workspace string) ([]protocol.Attachment, error) {
	if len(filePaths) == 0 {
		return []protocol.Attachment{}, nil
	}

	if len(filePaths) > MaxAttachmentsCmd {
		return nil, fmt.Errorf("too many files (max %d per command)", MaxAttachmentsCmd)
	}

	attachments := make([]protocol.Attachment, 0, len(filePaths))
	for _, filePath := range filePaths {
		att, err := UploadFile(filePath, proxyURL, workspace)
		if err != nil {
			return nil, err
		}
		attachments = append(attachments, *att)
	}

	return attachments, nil
}

// FileURL returns the public download URL for an attachment.
func FileURL(attachment protocol.Attachment, proxyURL string) string {
	if proxyURL == "" || attachment.FileId == "" {
		return ""
	}
	downloadURL := strings.TrimRight(proxyURL, "/") + "/files/" + url.PathEscape(attachment.FileId)
	query := url.Values{}
	if attachment.Filename != "" {
		query.Set("filename", attachment.Filename)
		downloadURL += "?" + query.Encode()
	}
	return downloadURL
}

// DownloadFile downloads an attachment from the proxy service to destination.
func DownloadFile(attachment protocol.Attachment, proxyURL, destination string) (int64, error) {
	if proxyURL == "" {
		return 0, fmt.Errorf("proxy URL not configured (set PROXY_URL environment variable)")
	}
	if attachment.FileId == "" {
		return 0, fmt.Errorf("attachment file ID is empty")
	}
	if destination == "" {
		destination = filepath.Base(attachment.Filename)
		if destination == "." || destination == string(filepath.Separator) || destination == "" {
			destination = attachment.FileId
		}
	}

	resp, err := (&http.Client{Timeout: RequestTimeout}).Get(FileURL(attachment, proxyURL))
	if err != nil {
		return 0, fmt.Errorf("download failed: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		respBody, _ := io.ReadAll(resp.Body)
		return 0, fmt.Errorf("download failed with status %d: %s", resp.StatusCode, string(respBody))
	}

	destination = filepath.Clean(destination)
	tempFile, err := os.CreateTemp(filepath.Dir(destination), ".nrc-download-*")
	if err != nil {
		return 0, fmt.Errorf("cannot create destination file: %v", err)
	}
	tempPath := tempFile.Name()
	defer os.Remove(tempPath)

	written, copyErr := io.Copy(tempFile, resp.Body)
	closeErr := tempFile.Close()
	if copyErr != nil {
		return 0, fmt.Errorf("cannot write destination file: %v", copyErr)
	}
	if closeErr != nil {
		return 0, fmt.Errorf("cannot close destination file: %v", closeErr)
	}
	if err := os.Rename(tempPath, destination); err != nil {
		return 0, fmt.Errorf("cannot save destination file: %v", err)
	}
	return written, nil
}
