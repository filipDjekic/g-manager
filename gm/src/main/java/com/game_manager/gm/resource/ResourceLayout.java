package com.game_manager.gm.resource;

import com.game_manager.gm.common.error.ApplicationException;
import java.util.List;
import java.util.Objects;
import java.util.TreeSet;
import org.springframework.http.HttpStatus;

final class ResourceLayout {
    private static final double TOLERANCE = 1e-7;

    private ResourceLayout() {}

    private record Axis(double x, double y) {
        double dot(Axis other) { return x * other.x + y * other.y; }
    }

    private record Footprint(Axis center, Axis u, Axis v, double halfWidth, double halfHeight) {
        static Footprint of(PhysicalResource resource) {
            return at(resource.getX(), resource.getY(), resource.getWidth(), resource.getHeight(), resource.getRotation());
        }

        static Footprint at(int x, int y, int width, int height, int rotation) {
            double angle = Math.toRadians(rotation % 360);
            Axis u = new Axis(Math.cos(angle), Math.sin(angle));
            return new Footprint(new Axis(x + width / 2.0, y + height / 2.0), u, new Axis(-u.y(), u.x()), width / 2.0, height / 2.0);
        }

        double radius(Axis axis) {
            return Math.abs(axis.dot(u)) * halfWidth + Math.abs(axis.dot(v)) * halfHeight;
        }

        double radiusX() { return radius(new Axis(1, 0)); }
        double radiusY() { return radius(new Axis(0, 1)); }

        boolean fits(Area area) {
            return center.x() - radiusX() >= -TOLERANCE && center.y() - radiusY() >= -TOLERANCE
                    && center.x() + radiusX() <= area.getMapWidth() + TOLERANCE
                    && center.y() + radiusY() <= area.getMapHeight() + TOLERANCE;
        }

        boolean overlaps(Footprint other) {
            Axis delta = new Axis(other.center.x() - center.x(), other.center.y() - center.y());
            // Touching edges are valid. A separating axis rules out intersection.
            for (Axis axis : List.of(u, v, other.u, other.v)) {
                if (Math.abs(delta.dot(axis)) >= radius(axis) + other.radius(axis) - TOLERANCE) return false;
            }
            return true;
        }
    }

    static void validate(Area area, PhysicalResource resource, List<PhysicalResource> neighbors) {
        Footprint box = Footprint.of(resource);
        if (resource.getX() < 0 || resource.getY() < 0 || resource.getWidth() < 1 || resource.getHeight() < 1 || !box.fits(area)) {
            throw invalid("Resurs „" + resource.getName() + "“ izlazi iz granica zone „" + area.getName() + "“.");
        }
        for (PhysicalResource neighbor : neighbors) {
            if (!Objects.equals(resource.getId(), neighbor.getId()) && box.overlaps(Footprint.of(neighbor))) {
                throw invalid("Resurs „" + resource.getName() + "“ se preklapa sa resursom „" + neighbor.getName() + "“.");
            }
        }
    }

    static void place(Area area, PhysicalResource resource, List<PhysicalResource> neighbors) {
        var occupied = neighbors.stream().map(Footprint::of).toList();
        Footprint origin = Footprint.at(0, 0, resource.getWidth(), resource.getHeight(), resource.getRotation());
        double left = origin.radiusX() - origin.center().x(), top = origin.radiusY() - origin.center().y();
        var xs = new TreeSet<Integer>();
        var ys = new TreeSet<Integer>();
        xs.add(coordinate(left));
        ys.add(coordinate(top));
        for (Footprint box : occupied) {
            xs.add(coordinate(box.center().x() + box.radiusX() + left));
            ys.add(coordinate(box.center().y() + box.radiusY() + top));
        }
        // Try the zone's origin and the edges of existing resources in reading order.
        for (int y : ys) {
            for (int x : xs) {
                Footprint candidate = Footprint.at(x, y, resource.getWidth(), resource.getHeight(), resource.getRotation());
                if (candidate.fits(area) && occupied.stream().noneMatch(candidate::overlaps)) {
                    resource.setX(x);
                    resource.setY(y);
                    return;
                }
            }
        }
        throw invalid("Nije pronađeno slobodno mesto za ove dimenzije u zoni „" + area.getName() + "“. Smanjite dimenzije ili oslobodite prostor.");
    }

    private static int coordinate(double value) { return Math.max(0, (int) Math.ceil(value - TOLERANCE)); }

    private static ApplicationException invalid(String message) {
        return new ApplicationException(HttpStatus.BAD_REQUEST, message);
    }
}
