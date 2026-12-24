package com.nf.net;

import java.lang.reflect.Field;
import java.lang.reflect.InvocationHandler;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executor;
import java.util.concurrent.TimeUnit;

/**
 * 通过系统 TetheringManager 开关网络共享（WLAN 热点 / USB 共享 / 蓝牙热点）。
 * root 下由 app_process 运行，纯反射实现。
 *
 * 类型与错误码全部在运行时从 android.net.TetheringManager 的常量读取，不写死数值：
 * 不同 Android 版本 / ROM 的 TETHERING_* 与 TETHER_ERROR_* 取值可能不同。
 *
 * 用法：com.nf.net.TetherCtl on|off [wifi|usb|bt]（缺省 = bt）
 * 输出：
 *   ON ok                 startTethering 回调成功
 *   DUP <值:常量名>        系统已有同类型请求（TETHER_ERROR_DUPLICATE_REQUEST），由调用方按实际状态复核
 *   OFF ok                stopTethering 已调用
 *   ERR <类名>: <信息>      失败（onTetheringFailed 的信息里带 值:常量名）
 */
public final class TetherCtl {
    public static void main(String[] args) {
        String act = args.length > 0 ? args[0] : "on";
        String kind = args.length > 1 ? args[1] : "bt";
        try {
            run(act, kind);
        } catch (Throwable t) {
            Throwable c = t;
            while (c.getCause() != null) c = c.getCause();
            System.out.println("ERR " + c.getClass().getName() + ": " + c.getMessage());
            System.exit(2);
        }
        System.exit(0);
    }

    /** 读取 TetheringManager 的 public static final int 常量；没有该字段返回 -1 */
    static int constInt(Class<?> cls, String name) {
        try {
            Field f = cls.getField(name);
            if (f.getType() == int.class) return f.getInt(null);
        } catch (Throwable ignored) {}
        return -1;
    }

    /** 反查数值对应的常量名（让错误信息自解释，不依赖写死的注释） */
    static String constName(Class<?> cls, String prefix, int val) {
        try {
            for (Field f : cls.getFields()) {
                if (f.getName().startsWith(prefix) && f.getType() == int.class && f.getInt(null) == val)
                    return f.getName();
            }
        } catch (Throwable ignored) {}
        return null;
    }

    /** wifi / usb / bt → TetheringManager.TETHERING_* 的实际取值（取不到时退回 AOSP 长期稳定的 0/1/2） */
    static int resolveType(Class<?> cls, String kind) {
        String field;
        int fallback;
        if ("wifi".equals(kind)) { field = "TETHERING_WIFI"; fallback = 0; }
        else if ("usb".equals(kind)) { field = "TETHERING_USB"; fallback = 1; }
        else if ("bt".equals(kind) || "bluetooth".equals(kind) || kind == null || kind.length() == 0) {
            field = "TETHERING_BLUETOOTH"; fallback = 2;
        } else {
            throw new RuntimeException("unknown type " + kind);
        }
        int v = constInt(cls, field);
        return v >= 0 ? v : fallback;
    }

    static void run(String act, String kind) throws Exception {
        try { Class.forName("android.os.Looper").getMethod("prepareMainLooper").invoke(null); } catch (Throwable ignored) {}
        Class<?> at = Class.forName("android.app.ActivityThread");
        Object thread = at.getMethod("systemMain").invoke(null);
        Object ctx = at.getMethod("getSystemContext").invoke(thread);
        Object tm = ctx.getClass().getMethod("getSystemService", String.class).invoke(ctx, "tethering");
        if (tm == null) throw new RuntimeException("TetheringManager service not found");

        Class<?> def = null;
        try { def = Class.forName("android.net.TetheringManager"); } catch (Throwable ignored) {}
        if (def == null) def = tm.getClass();
        int type = resolveType(def, kind);

        if ("off".equals(act)) {
            Method stop = tm.getClass().getMethod("stopTethering", int.class);
            stop.invoke(tm, type);
            System.out.println("OFF ok");
            return;
        }
        if (!"on".equals(act)) throw new RuntimeException("unknown action " + act);

        // 不主动停其它类型的共享：系统同一时刻只允许一种共享，由系统自己仲裁。

        Class<?> cbCls = Class.forName("android.net.TetheringManager$StartTetheringCallback");
        if (!cbCls.isInterface()) throw new RuntimeException("callback is not interface; unsupported runtime");
        final CountDownLatch latch = new CountDownLatch(1);
        final int[] err = new int[]{-999};
        InvocationHandler h = new InvocationHandler() {
            public Object invoke(Object proxy, Method m, Object[] a) {
                String n = m.getName();
                if ("onTetheringStarted".equals(n)) { err[0] = 0; latch.countDown(); return null; }
                if ("onTetheringFailed".equals(n)) { err[0] = (a != null && a.length > 0 && a[0] instanceof Integer) ? (Integer) a[0] : -1; latch.countDown(); return null; }
                if ("toString".equals(n)) return "NfTetherCallback";
                if ("hashCode".equals(n)) return System.identityHashCode(proxy);
                if ("equals".equals(n)) return proxy == a[0];
                return null;
            }
        };
        ClassLoader cl = cbCls.getClassLoader();
        if (cl == null) cl = Thread.currentThread().getContextClassLoader();
        Object cb = Proxy.newProxyInstance(cl, new Class<?>[]{cbCls}, h);
        Executor ex = new Executor() { public void execute(Runnable r) { r.run(); } };
        Method start = null;
        for (Method m : tm.getClass().getMethods()) {
            if ("startTethering".equals(m.getName()) && m.getParameterTypes().length == 3
                    && m.getParameterTypes()[0] == int.class) { start = m; break; }
        }
        if (start == null) throw new RuntimeException("startTethering(int,Executor,Callback) not found");
        start.invoke(tm, type, ex, cb);
        boolean ok = latch.await(15, TimeUnit.SECONDS);
        if (!ok) throw new RuntimeException("callback timeout");
        if (err[0] == 0) {
            System.out.println("ON ok");
            return;
        }
        int dup = constInt(def, "TETHER_ERROR_DUPLICATE_REQUEST");
        String ename = constName(def, "TETHER_ERROR_", err[0]);
        String tag = err[0] + (ename != null ? ":" + ename : "");
        if (dup >= 0 && err[0] == dup) {
            // 系统已有同类型请求（可能正在开启或已开启）：交给调用方按实际状态复核
            System.out.println("DUP " + tag);
            return;
        }
        throw new RuntimeException("onTetheringFailed(" + tag + ")");
    }
}