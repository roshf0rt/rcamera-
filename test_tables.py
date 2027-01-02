import io, unittest
import numpy as np
from PIL import Image
from tables import tetra,encode,atlas

class TestColor(unittest.TestCase):
    def test_interpolation(self):
        points=np.vstack([np.random.default_rng(42).random((8192,3)),np.zeros(3),np.ones(3)])
        identity=np.indices((65,65,65))[::-1].transpose(1,2,3,0)/64
        np.testing.assert_allclose(tetra(identity,points),points,atol=1e-8)
    def test_fixed_neutral(self):
        # Linear 0.12 after the 1.5x compensation gives LogC3 18% grey.
        mid=1.055*.12**(1/2.4)-.055
        np.testing.assert_allclose(encode(np.array([[mid]*3])),.391,atol=.001)
        np.testing.assert_allclose(encode(np.zeros((1,3))),.092809,atol=1e-8)
    def test_png_slices(self):
        source=np.random.default_rng(67).integers(0,256,(64,64,64,4),dtype=np.uint8)
        img=np.asarray(Image.open(io.BytesIO(atlas(source))))
        for b in range(64):
            x=b%8*64
            y=b//8*64
            np.testing.assert_array_equal(img[y:y+64,x:x+64],source[b])
if __name__=='__main__':
    unittest.main()
