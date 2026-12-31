import java.io.DataOutputStream;
import java.io.File;
import java.io.OutputStream;
import java.security.DigestOutputStream;
import java.security.MessageDigest;
import java.util.HexFormat;
import java.util.TreeSet;
import java.util.jar.JarFile;
import java.util.zip.ZipFile;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.FieldNode;
import org.objectweb.asm.tree.InnerClassNode;
import org.objectweb.asm.tree.MethodNode;

/** Fingerprints the Java 21 linkage surface without loading the runtime classes. */
public final class MCGLRuntimeInterface {
    private static final int VISIBLE = Opcodes.ACC_PUBLIC | Opcodes.ACC_PROTECTED;
    private static final int CLASS_FLAGS = VISIBLE | Opcodes.ACC_FINAL | Opcodes.ACC_ABSTRACT
        | Opcodes.ACC_INTERFACE | Opcodes.ACC_ANNOTATION | Opcodes.ACC_ENUM;
    private static final int MEMBER_FLAGS = VISIBLE | Opcodes.ACC_STATIC | Opcodes.ACC_FINAL | Opcodes.ACC_ABSTRACT;

    public static void main(String[] args) throws Exception {
        for (String file : args) System.out.println(fingerprint(new File(file)));
    }

    private static boolean isBridgeClass(String path) {
        return path.endsWith(".class") && (path.startsWith("org/lwjgl/")
            || path.startsWith("local/mcgl/lwjgl3/") || path.startsWith("local/mcgl/perf/")
            || path.startsWith("local/mcgl/render/legacy/") || path.startsWith("local/mcgl/render/game/")
            || path.startsWith("local/mcgl/render/Game") || path.equals("local/mcgl/render/RenderSystem.class")
            || path.equals("local/mcgl/render/ChunkTessellator.class")
            || path.equals("local/mcgl/render/ChunkMeshBuilder$Sink.class"));
    }

    static String fingerprint(File file) throws Exception {
        var records = new TreeSet<String>();
        try (var jar = new JarFile(file, false, ZipFile.OPEN_READ, Runtime.Version.parse("21"))) {
            for (var entry : jar.versionedStream().toList()) {
                String path = entry.getName();
                if (!isBridgeClass(path)) continue;
                var type = new ClassNode();
                try (var bytes = jar.getInputStream(entry)) {
                    new ClassReader(bytes).accept(type, ClassReader.SKIP_CODE | ClassReader.SKIP_DEBUG | ClassReader.SKIP_FRAMES);
                }
                if (!path.equals(type.name + ".class")) throw new IllegalArgumentException("Invalid class entry: " + path);
                int access = type.access;
                for (InnerClassNode nested : type.innerClasses) {
                    if (type.name.equals(nested.name)) access = nested.access;
                }
                if ((access & VISIBLE) == 0) continue;
                records.add("class " + type.name + " " + (access & CLASS_FLAGS) + " " + type.superName
                    + " " + String.join(" ", type.interfaces));
                for (FieldNode field : type.fields) {
                    if ((field.access & VISIBLE) == 0) continue;
                    String constant = field.value == null ? "no-constant" : "constant " + field.value;
                    records.add("field " + type.name + " " + field.name + " " + field.desc
                        + " " + (field.access & MEMBER_FLAGS) + " " + constant);
                }
                for (MethodNode method : type.methods) {
                    if ((method.access & VISIBLE) == 0) continue;
                    records.add("method " + type.name + " " + method.name + " " + method.desc + " " + (method.access & MEMBER_FLAGS));
                }
            }
        }
        if (records.isEmpty()) throw new IllegalArgumentException("Missing runtime interface: " + file);
        var sha = MessageDigest.getInstance("SHA-256");
        try (var output = new DataOutputStream(new DigestOutputStream(OutputStream.nullOutputStream(), sha))) {
            output.writeUTF("mcgl-runtime-interface-1");
            for (String record : records) output.writeUTF(record);
        }
        return HexFormat.of().formatHex(sha.digest());
    }
}
