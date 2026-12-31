package local.mcgl.render.backend;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import local.mcgl.render.*;

/** MCGL uses independent GL_LINES. Split visible runs in pixel space for both Core and Metal. */
final class GameLineStipple {
    private GameLineStipple() {}

    static MeshData split(MeshData mesh, GameMatrices matrices, int width, int height, int repeat, int pattern) {
        if (pattern == 0xffff) return mesh;
        if (pattern == 0 || width <= 0 || height <= 0) return null;
        int stride = mesh.layout().stride(), other = -1;
        for (VertexLayout.Attribute field : mesh.layout().attributes()) if (field.location == 9) other = field.offset;
        if (other < 0 || mesh.vertexCount() % 4 != 0) throw new IllegalArgumentException("Expected expanded lines");
        double[] transform = GameMatrices.multiply(matrices.projection(), matrices.modelView());
        ByteBuffer input = mesh.vertices();
        // Keep pathological projections and alternating one-pixel patterns bounded.
        int limit = 8 * 1024 * 1024;
        ByteBuffer out = ByteBuffer.allocate(Math.min(limit, Math.max(4096, input.remaining()))).order(ByteOrder.nativeOrder());
        float[] point = new float[4], a = new float[4], b = new float[4];
        for (int base = 0; base < input.limit(); base += stride * 4) {
            project(transform, input, base, point, a);
            project(transform, input, base + stride * 2, point, b);
            double start = 0, end = 1;
            // Clip in homogeneous space before dividing by w, including near-plane crossings.
            for (int axis = 0; axis < 3; axis++) for (int sign = -1; sign <= 1; sign += 2) {
                double da = a[3] + sign * a[axis], db = b[3] + sign * b[axis];
                if (da < 0 && db < 0) end = -1;
                else if (da < 0) start = Math.max(start, da / (da - db));
                else if (db < 0) end = Math.min(end, da / (da - db));
            }
            if (start >= end) continue;
            double w0 = mix(a[3], b[3], start), w1 = mix(a[3], b[3], end);
            if (!(w0 > 0 && w1 > 0)) continue;
            double x = mix(a[0], b[0], end) / w1 - mix(a[0], b[0], start) / w0;
            double y = mix(a[1], b[1], end) / w1 - mix(a[1], b[1], start) / w0;
            double length = Math.max(Math.abs(x) * width, Math.abs(y) * height) * 0.5;
            if (!(length > 0)) continue;
            if (length > 65536) return mesh;
            for (int i = 0; i * repeat < length;) {
                if ((pattern & (1 << (i & 15))) == 0) { i++; continue; }
                double first = i * repeat / length;
                do { i++; } while (i * repeat < length && (pattern & (1 << (i & 15))) != 0);
                double last = Math.min(1, i * repeat / length);
                double t0 = mix(start, end, perspective(first, w0, w1));
                double t1 = mix(start, end, perspective(last, w0, w1));
                if (out.remaining() < stride * 4) {
                    if (out.capacity() == limit) return mesh;
                    ByteBuffer larger = ByteBuffer.allocate(Math.min(limit, out.capacity() * 2)).order(ByteOrder.nativeOrder());
                    out.flip(); larger.put(out); out = larger;
                }
                for (int corner = 0; corner < 4; corner++) {
                    int dst = out.position(), src = base + corner * stride;
                    for (int k = 0; k < stride; k += 4) out.putInt(input.getInt(src + k));
                    for (int k = 0; k < 12; k += 4) {
                        double u = input.getFloat(base + k), v = input.getFloat(base + 2 * stride + k);
                        out.putFloat(dst + k, (float) mix(u, v, corner < 2 ? t0 : t1));
                        out.putFloat(dst + other + k, (float) mix(u, v, corner < 2 ? t1 : t0));
                    }
                }
            }
        }
        if (out.position() == 0) return null;
        out.flip();
        ByteBuffer direct = ByteBuffer.allocateDirect(out.remaining()).order(ByteOrder.nativeOrder());
        direct.put(out).flip();
        return MeshData.takeOwnedVertices(mesh.layout(), direct, IndexData.quads(direct.remaining() / stride));
    }

    private static double mix(double a, double b, double t) { return a + (b - a) * t; }
    private static double perspective(double t, double w0, double w1) { return t * w0 / mix(w1, w0, t); }
    private static void project(double[] transform, ByteBuffer in, int at, float[] p, float[] clip) {
        p[0] = in.getFloat(at); p[1] = in.getFloat(at + 4); p[2] = in.getFloat(at + 8); p[3] = 1;
        GameMatrices.transform(transform, p, clip);
    }
}
