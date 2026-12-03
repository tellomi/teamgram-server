package chatbox

import "sync"

// The in-process copy of a link-preview JPEG. The bytes are also written to
// object storage. This cache exists so upload.getFile does not dial storage
// for a picture this process just fetched. It used to keep every picture
// until the process exited, which is the bff and msg processes.
const (
	defaultWebPhotoMaxEntries = 128
	defaultWebPhotoMaxBytes   = 32 << 20
)

var (
	webPhotoMaxEntries = defaultWebPhotoMaxEntries
	webPhotoMaxBytes   = defaultWebPhotoMaxBytes
)

type webPhotoCache struct {
	mu    sync.Mutex
	order []int64
	items map[int64]storedPhoto
	bytes int
}

var webPhotos = webPhotoCache{items: map[int64]storedPhoto{}}

func (c *webPhotoCache) load(id int64) (storedPhoto, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	p, ok := c.items[id]
	if !ok {
		return storedPhoto{}, false
	}
	c.touchLocked(id)
	return p, true
}

func (c *webPhotoCache) store(id int64, p storedPhoto) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if old, ok := c.items[id]; ok {
		c.bytes -= len(old.body)
		c.dropLocked(id)
	}
	c.items[id] = p
	c.order = append(c.order, id)
	c.bytes += len(p.body)
	c.evictLocked()
}

func (c *webPhotoCache) touchLocked(id int64) {
	for i, cur := range c.order {
		if cur != id {
			continue
		}
		if i == len(c.order)-1 {
			return
		}
		next := make([]int64, 0, len(c.order))
		next = append(next, c.order[:i]...)
		next = append(next, c.order[i+1:]...)
		next = append(next, id)
		c.order = next
		return
	}
}

func (c *webPhotoCache) dropLocked(id int64) {
	for i, cur := range c.order {
		if cur != id {
			continue
		}
		c.order = append(c.order[:i], c.order[i+1:]...)
		return
	}
}

func (c *webPhotoCache) evictLocked() {
	for len(c.order) > 1 && (len(c.order) > webPhotoMaxEntries || c.bytes > webPhotoMaxBytes) {
		id := c.order[0]
		c.order = c.order[1:]
		old := c.items[id]
		delete(c.items, id)
		c.bytes -= len(old.body)
		if c.bytes < 0 {
			c.bytes = 0
		}
	}
}

func resetWebPhotoCache() {
	webPhotos.mu.Lock()
	defer webPhotos.mu.Unlock()
	webPhotos.order = nil
	webPhotos.items = map[int64]storedPhoto{}
	webPhotos.bytes = 0
}
