import java.io.File;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.jar.JarEntry;
import java.util.jar.JarOutputStream;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.Opcodes;

public final class RuntimeInterfaceTest implements Opcodes {
    public static void main(String[] args) throws Exception {
        Path root = Path.of(args[0]);
        var original = jar(root.resolve("original.jar"), "()I", 1, false);
        var rebuilt = jar(root.resolve("rebuilt.jar"), "()I", 2, true);
        var incompatible = jar(root.resolve("incompatible.jar"), "(I)I", 2, true);
        String interfaceHash = MCGLRuntimeInterface.fingerprint(original);
        if (Files.mismatch(original.toPath(), rebuilt.toPath()) < 0
                || !interfaceHash.equals(MCGLRuntimeInterface.fingerprint(rebuilt))
                || interfaceHash.equals(MCGLRuntimeInterface.fingerprint(incompatible))) {
            throw new AssertionError("Expected stable interface for implementation changes and a new interface for a new descriptor");
        }
        System.out.println("RUNTIME_INTERFACE_PASS implementation rebuild accepted, changed method descriptor rejected");
    }

    private static File jar(Path output, String descriptor, int result, boolean extra) throws Exception {
        try (var jar = new JarOutputStream(Files.newOutputStream(output))) {
            addClass(jar, "org/lwjgl/TestBinding", descriptor, result, extra);
            if (extra) addClass(jar, "local/mcgl/render/backend/Unrelated", "()I", result, false);
        }
        return output.toFile();
    }

    private static void addClass(JarOutputStream jar, String name, String descriptor, int result, boolean extra) throws Exception {
        var type = new ClassWriter(0);
        type.visit(V1_7, ACC_PUBLIC | ACC_FINAL, name, null, "java/lang/Object", null);
        if (extra) type.visitField(ACC_PRIVATE, "cache", "I", null, null).visitEnd();
        var method = type.visitMethod(ACC_PUBLIC | ACC_STATIC, "result", descriptor, null, null);
        method.visitCode();
        method.visitLdcInsn(result);
        method.visitInsn(IRETURN);
        method.visitMaxs(1, descriptor.equals("()I") ? 0 : 1);
        method.visitEnd();
        type.visitEnd();
        jar.putNextEntry(new JarEntry(name + ".class"));
        jar.write(type.toByteArray());
        jar.closeEntry();
    }
}
