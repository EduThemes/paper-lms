package service

import (
	"archive/zip"
	"bytes"
	"errors"
	"strings"
	"testing"

	"github.com/EduThemes/paper-lms/internal/security"
)

func zipOf(t *testing.T, entries map[string]string) *zip.Reader {
	t.Helper()
	var buf bytes.Buffer
	w := zip.NewWriter(&buf)
	for name, body := range entries {
		fw, err := w.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := fw.Write([]byte(body)); err != nil {
			t.Fatal(err)
		}
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	r, err := zip.NewReader(bytes.NewReader(buf.Bytes()), int64(buf.Len()))
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func TestNewZipEntriesAllowance(t *testing.T) {
	small := newZipEntries(zipOf(t, map[string]string{"a.html": "hi"}).File)
	if small.readsLeft != zipReadAllowanceFloor {
		t.Fatalf("small package: allowance %d, want the floor %d", small.readsLeft, zipReadAllowanceFloor)
	}

	big := &zip.File{FileHeader: zip.FileHeader{Name: "big.html", UncompressedSize64: 100 << 20}}
	z := newZipEntries([]*zip.File{big})
	if want := uint64(100<<20) * zipReadAllowanceFactor; z.readsLeft != want {
		t.Fatalf("large package: allowance %d, want %d", z.readsLeft, want)
	}
	if z.files["big.html"] != big {
		t.Fatal("entry not indexed by name")
	}
}

// One page pointed at by many manifest resources is read once per
// resource. The allowance stops that being decompressed without limit.
func TestReadZipFileAllowanceStopsRepeatReads(t *testing.T) {
	page := strings.Repeat("A", 1000)
	z := newZipEntries(zipOf(t, map[string]string{"wiki_content/page.html": page}).File)
	z.readsLeft = 2500 // room for two reads, not three

	for i := 0; i < 2; i++ {
		data, err := readZipFile(z, "wiki_content/page.html")
		if err != nil {
			t.Fatalf("read %d: %v", i+1, err)
		}
		if string(data) != page {
			t.Fatalf("read %d: wrong content", i+1)
		}
	}
	if _, err := readZipFile(z, "/wiki_content/page.html"); !errors.Is(err, security.ErrZipTooLarge) {
		t.Fatalf("third read: err = %v, want ErrZipTooLarge", err)
	}
	if z.readsLeft != 500 {
		t.Fatalf("a refused read must not be charged: readsLeft = %d, want 500", z.readsLeft)
	}
}

func TestReadZipFileMissing(t *testing.T) {
	z := newZipEntries(zipOf(t, map[string]string{"a.xml": "<a/>"}).File)
	before := z.readsLeft
	if _, err := readZipFile(z, "missing.xml"); err == nil {
		t.Fatal("want an error for a missing entry")
	}
	if z.readsLeft != before {
		t.Fatal("a missing entry must not be charged")
	}
}
