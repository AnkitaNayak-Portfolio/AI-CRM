import axios from "axios";

export const API_URL = process.env.NEXT_PUBLIC_API_URL || process.env.NEXT_PUBLIC_BACKEND_URL || "http://localhost:5000";

export const axiosInstance = axios.create({
  baseURL: API_URL,
  headers: {
    "Content-Type": "application/json",
  },
});

axiosInstance.interceptors.request.use(
  (config) => {
    if (typeof window !== "undefined") {
      const token = localStorage.getItem("token");
      console.log("[Axios Interceptor] Requesting:", config.url, "Token:", token ? "Found" : "Missing");
      if (token) {
        config.headers.set("Authorization", `Bearer ${token}`);
      }
    }
    return config;
  },
  (error) => {
    return Promise.reject(error);
  }
);

axiosInstance.interceptors.response.use(
  (response) => response,
  (error) => {
    if (typeof window !== "undefined") {
      const status = error?.response?.status;
      const msg = String(error?.response?.data?.error || "").toLowerCase();
      const isAuthFailure =
        status === 401 ||
        (status === 403 && (msg.includes("expired token") || msg.includes("unauthorized")));
      const isLoginRequest = String(error?.config?.url || "").includes("/auth/login");

      if (isAuthFailure && !isLoginRequest) {
        localStorage.removeItem("token");
        localStorage.removeItem("user");
        if (!window.location.pathname.startsWith("/auth/")) {
          window.location.href = "/auth/login";
        }
      }
    }
    return Promise.reject(error);
  }
);

export default axiosInstance;
