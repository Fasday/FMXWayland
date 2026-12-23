# Third-party notices

## CLOUDS texture in `src/FMX.Filter.res`

Copyright © Microsoft 2008

The texture is adapted from [clouds.png](https://github.com/itfunly/WPFFx/blob/5fd55fb58833f21adf3d3168f28a3c8c5605be95/WPF/TransitionEffects/Images/clouds.png)
in the Windows Presentation Foundation Pixel Shader Effects Library (WPFFx). The texture is distributed
under the [original project's Microsoft Public License](https://web.archive.org/web/20170502085211/http://wpffx.codeplex.com/license),
separately from the MIT license for FireLinux. Keep this notice and the license below with the texture.

### Rebuilding the resource

The resource is ready to use. To reproduce it, download the linked 512 × 512 PNG as `clouds.png`
(SHA-256: `ca2027893241e97731d001d49549629bb3e441fe48c12d02464c9f691deba877`).
Convert it with NumPy 2.4.6, Pillow 12.1.1 and libjpeg-turbo 3.1.3. Average each 2 × 2 block
and apply a mild sharpening filter before JPEG encoding to preserve the texture's fine detail.

```python
import numpy as np
from PIL import Image

with Image.open('clouds.png') as source:
    pixels = np.asarray(source.convert('RGB'))

# Keep the block sums at full precision until after sharpening.
sums = pixels.reshape(256, 2, 256, 2, 3).sum(axis=(1, 3), dtype=np.int32)
p = np.pad(sums, ((1, 1), (1, 1), (0, 0)), mode='reflect')
neighbors = p[:-2, 1:-1] + p[2:, 1:-1] + p[1:-1, :-2] + p[1:-1, 2:]
# Add 1/8 of the four-neighbor Laplacian and a quarter-level rounding bias.
rgb = ((12 * sums - neighbors + 8) // 32).clip(0, 255).astype('uint8')
Image.fromarray(rgb).save('clouds256.jpg', quality=94, subsampling='4:2:0', optimize=True)
```

Save the following as `Clouds.rc` next to the JPEG:

```rc
LANGUAGE 9, 1
CLOUDS RCDATA "clouds256.jpg"
```

Run `rc.exe /fo FMX.Filter.res Clouds.rc` in that directory and place the result in `src`.

## Microsoft Public License (Ms-PL)

This license governs use of the accompanying software. If you use the software, you accept this license. If you do not accept the license, do not use the software.

### 1. Definitions

The terms "reproduce," "reproduction," "derivative works," and "distribution" have the same meaning here as under U.S. copyright law.

A "contribution" is the original software, or any additions or changes to the software.

A "contributor" is any person that distributes its contribution under this license.

"Licensed patents" are a contributor's patent claims that read directly on its contribution.

### 2. Grant of Rights

(A) Copyright Grant- Subject to the terms of this license, including the license conditions and limitations in section 3, each contributor grants you a non-exclusive, worldwide, royalty-free copyright license to reproduce its contribution, prepare derivative works of its contribution, and distribute its contribution or any derivative works that you create.

(B) Patent Grant- Subject to the terms of this license, including the license conditions and limitations in section 3, each contributor grants you a non-exclusive, worldwide, royalty-free license under its licensed patents to make, have made, use, sell, offer for sale, import, and/or otherwise dispose of its contribution in the software or derivative works of the contribution in the software.

### 3. Conditions and Limitations

(A) No Trademark License- This license does not grant you rights to use any contributors' name, logo, or trademarks.

(B) If you bring a patent claim against any contributor over patents that you claim are infringed by the software, your patent license from such contributor to the software ends automatically.

(C) If you distribute any portion of the software, you must retain all copyright, patent, trademark, and attribution notices that are present in the software.

(D) If you distribute any portion of the software in source code form, you may do so only under this license by including a complete copy of this license with your distribution. If you distribute any portion of the software in compiled or object code form, you may only do so under a license that complies with this license.

(E) The software is licensed "as-is." You bear the risk of using it. The contributors give no express warranties, guarantees or conditions. You may have additional consumer rights under your local laws which this license cannot change. To the extent permitted under your local laws, the contributors exclude the implied warranties of merchantability, fitness for a particular purpose and non-infringement.
