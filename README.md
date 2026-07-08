# stereo2spatial

A web service to convert stereoscopic images to Apple's spatial HEIC format.

## Usage

```sh
swift run
```

Access stereo2spatial at http://localhost:8080.

## Environment Variables

- `UPLOAD_SECRET` - Require Bearer token for uploads (disables web UI)
- `PRIORITY_SECRET` - Bearer token for priority queue access
- `MAX_UPLOAD_SIZE` - Max file size in bytes (default: 50MB)
- `DOWNLOAD_ALLOWED_HOSTS` - Comma-separated hosts the server may fetch images from Empty (default) disables remote URL fetching.

## API

### Single stereo image
```bash
curl -X POST "http://localhost:8080/convert" \
  -F "stereo=@stereo.jpg" \
  -o spatial.heic
```

### Separate left/right images
```bash
curl -X POST "http://localhost:8080/convert" \
  -F "left=@left.jpg" \
  -F "right=@right.jpg" \
  -o spatial.heic
```

### From URL
```bash
curl "http://localhost:8080/convert?url=https://example.com/stereo.jpg" \
  -o spatial.heic
```

### Optional parameters

- `type` (`lr`, `rl`, `ba`, `ab`, `anaglyph`, `rgbd`, `autostereogram`)
- `baseline` (>= 0)
- `fov` (> 0, < 180)
- `disparity` (>= -1, <= 1)
- `half` (`1` to upscale half-resolution SBS/OU - default `0`)
- `colors` (anaglyph: `red-cyan`, `red-green`, `red-blue`, `green-magenta`, `amber-blue` - default `red-cyan`)
- `greyscale` (`0` to keep anaglyph eyes' filtered channels in color - default `1`)
- `depth` (rgbd polarity: `auto`, `near-white`, `far-white` - default `auto`)
- `vergence` (autostereogram viewing method: `divergent`, `cross` - default `divergent`)
- `period` (autostereogram pattern period in px: `auto`, >= 0 - default `auto`)
- `strip` (`1` to remove non-spatial metadata - default `0`)

## Requirements

macOS 14.0+
