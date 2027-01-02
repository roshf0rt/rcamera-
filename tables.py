"""Generate 64^3 sRGB lookup data for the two iOS extensions and local filter cards."""
import io, struct, zlib
import numpy as np

def tetra(cube, points):
    v = points.clip(0,1)*64
    i = np.minimum(v.astype(int),63)
    f = v-i
    order = np.argsort(-f,axis=1)
    a,b,c = np.take_along_axis(f,order,axis=1).T
    e = np.eye(3,dtype=int)
    def at(j):
        return cube[tuple(j[:,::-1].T)]
    return ((1-a[:,None])*at(i)+(a-b)[:,None]*at(i+e[order[:,0]])+
            (b-c)[:,None]*at(i+1-e[order[:,2]])+c[:,None]*at(i+1))

def encode(srgb):
    rgb = np.where(srgb > .04045, ((srgb+.055)/1.055)**2.4, srgb/12.92)
    # D65 linear sRGB -> ARRI Wide Gamut 3; midtone compensation for rendered stills.
    awg = (rgb @ np.array([[.631321,.270800,.097879],
                           [.036820,.793037,.170143],
                           [.017370,.148789,.833841]]).T) * 1.5
    return np.where(awg>.010591,.247190*np.log10(awg*5.555556+.052272)+.385537,
                    awg*5.367655+.092809)

def convert(ipa):
    code = encode(np.indices((64,64,64))[::-1].reshape(3,-1).T/63)
    tables = {}
    for path in ipa.namelist():
        if path.count('/') != 2 or not path.endswith('.cube') or 'LogC3_AWG_to_sRGB' not in path:
            continue
        data = io.BytesIO(ipa.read(path))
        data.readline()
        assert data.readline().strip() == b'LUT_3D_SIZE 65'
        cube = np.loadtxt(data).reshape(65,65,65,3)
        assert np.isfinite(cube).all()
        label = 'Reverse' if 'reverseCrossover' in path else 'Normal'
        assert label not in tables
        tables[label] = tetra(cube,code)
    assert set(tables) == {'Normal','Reverse'}
    tables['Balance'] = (tables['Normal']+tables['Reverse'])/2
    for name,color in tables.items():
        rgba = np.full((64**3,4),255,dtype=np.uint8)
        rgba[:,:3] = np.rint(255*color.clip(0,1))
        tables[name] = rgba.reshape(64,64,64,4)
    return tables

def atlas(cube):
    # 8x8 blue slices. Each row has one PNG filter marker before its bytes.
    pixels = cube.reshape(8,8,64,64,4).transpose(0,2,1,3,4).reshape(512,512,4)
    def chunk(tag,body):
        return struct.pack('>I',len(body))+tag+body+struct.pack('>I',zlib.crc32(tag+body))
    scan = b''.join(b'\0'+row.tobytes() for row in pixels)
    return (b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',512,512,8,6,0,0,0))+
            chunk(b'IDAT',zlib.compress(scan,9))+chunk(b'IEND',b''))
