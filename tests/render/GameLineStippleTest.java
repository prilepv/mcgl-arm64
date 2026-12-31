package local.mcgl.render.backend;

import local.mcgl.render.*;

public final class GameLineStippleTest {
    private static void check(boolean ok) {
        if (!ok) throw new AssertionError("Incorrect stippled geometry");
    }

    public static void main(String[] args) {
        GameMatrices matrices = new GameMatrices();
        int[] raw = new int[16];
        raw[0] = Float.floatToIntBits(-1);
        raw[8] = Float.floatToIntBits(1);
        MeshData line = GameGeometry.raw(raw, 16, 2, 1, false, true, false, false, false, false).mesh;
        for (int repeat : new int[]{1, 2, 4}) {
            MeshData split = GameLineStipple.split(line, matrices, 16, 16, repeat, 0x5555);
            check(split.vertexCount() == 32 / repeat && split.indices().count() == 48 / repeat);
            int stride = split.layout().stride();
            check(split.vertices().getFloat(0) == -1);
            check(split.vertices().getFloat(2 * stride) == -1 + repeat / 8f);
            check(split.vertices().getFloat(32) == -1 + repeat / 8f);
            check(split.vertices().getFloat(2 * stride + 32) == -1);
            check(MetalSceneGeometry.lines(split, new GameRenderState(), 1).indices().count() == 16 / repeat);
        }
        check(GameLineStipple.split(line, matrices, 16, 16, 1, 0) == null);
        check(GameLineStipple.split(line, matrices, 16, 16, 1, 65535) == line);
        check(GameLineStipple.split(line, matrices, 16, 16, 1, 0x8000).vertices().getFloat(0) == 0.875f);
        matrices.translate(0, 0, 2);
        check(GameLineStipple.split(line, matrices, 16, 16, 1, 0x5555) == null);
        System.out.println("LINE_STIPPLE_PASS Core geometry, Metal indices, clipping, repeat and pattern");
    }
}
