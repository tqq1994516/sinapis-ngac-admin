import { Route, Routes } from "react-router-dom";
import { Layout } from "@/components/Layout";
import { RequireRoute } from "@/components/RouteGuard";
import HomePage from "@/pages/HomePage/HomePage";
import PolicyPage from "@/pages/PolicyPage/PolicyPage";
import NotFoundPage from "@/pages/NotFoundPage/NotFoundPage";

export default function App() {
  return (
    <Routes>
      <Route element={<Layout />}>
        <Route index element={<HomePage />} />
        <Route
          path="policy"
          element={
            <RequireRoute policy="ui:policy-admin">
              <PolicyPage />
            </RequireRoute>
          }
        />
        <Route path="*" element={<NotFoundPage />} />
      </Route>
    </Routes>
  );
}
